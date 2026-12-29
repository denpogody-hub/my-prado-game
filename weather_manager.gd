extends Node3D

@export var latitude: float = 60.2092
@export var longitude: float = 151.0939
@export var day_speed_hours_per_sec: float = 0.035
@export var enable_volumetric_fog: bool = false
@export var enable_glow: bool = false
@export var shadow_distance: float = 90.0
@export var star_count: int = 2200
# ДАЛЬНОСТЬ ВИДИМОСТИ В ЯСНУЮ ПОГОДУ. ТУМАН НЕ ДОЛЖЕН БЕЛИТЬ БЛИЖНИЕ СОПКИ.
@export_range(500.0, 20000.0, 100.0) var clear_fog_begin_m: float = 6000.0
@export_range(5000.0, 45000.0, 500.0) var clear_fog_end_m: float = 42000.0
@export_range(0.5, 6.0, 0.1) var clear_fog_curve: float = 2.6
# СДВИГ ЦВЕТА ТУМАНА В СЕРО-СИНИЙ СЛАНЕЦ, ЧТОБЫ ДАЛЬНИЕ ГОРЫ НЕ БЫЛИ БЕЛЫМИ
@export_range(0.0, 1.0, 0.05) var fog_darken: float = 0.35

enum Weather { CLEAR, CUMULUS, OVERCAST, THUNDERSTORM, FOGGY, RAINY, SNOWY }
enum CloudType { CIRRUS, CUMULUS, STORM }

var sun: DirectionalLight3D
var world_env: WorldEnvironment
var rain: GPUParticles3D
var player: Node3D
var http: HTTPRequest

var current_weather: Weather = Weather.CUMULUS
var current_cloud_type: CloudType = CloudType.CUMULUS
var is_winter: bool = false
var is_karamken_mode: bool = false
var auto_cycle_enabled: bool = true
var game_hour: float = 5.45
var weather_timer: float = 45.0
var cumulus_factor: float = 1.0
var storm_factor: float = 0.0
var fog_factor: float = 0.0
var precip_factor: float = 0.0
var wind_factor: float = 0.2
var active_precip_is_snow: bool = false
var cloud_drift := Vector2.ZERO
var lightning_light: OmniLight3D
var lightning_timer: float = 5.0
var lightning_flash: float = 0.0
var stars_dome: MultiMeshInstance3D
var star_mat: ShaderMaterial
var sun_visual: MeshInstance3D
var sun_mat: ShaderMaterial
var moon_visual: MeshInstance3D
var moon_mat: ShaderMaterial
var sky_shader_mat: ShaderMaterial
var cloud_tex: ImageTexture
var precip_mat: StandardMaterial3D
var snow_mat: ShaderMaterial
var terrain_mat_ref: ShaderMaterial
var trail: PackedVector3Array = []
var last_pos: Vector3 = Vector3(999, 999, 999)
var menu_panel: PanelContainer
var karamken_label: Label
var auto_btn: Button
var fog_btn: Button
var glow_btn: Button
var weather_summary_text: String = "пос. Карамкен:\nЗагрузка прогноза..."
var moon_summary_text: String = ""
var live_temp: float = -22.0
var live_code: int = 3
var live_wind: float = 12.0
var live_is_day: bool = false
var live_hour: int = 12
var data_loaded: bool = false

func _ready() -> void:
	var root := get_tree().current_scene
	if root:
		sun = root.find_child("DirectionalLight3D", true, false) as DirectionalLight3D
		world_env = root.find_child("WorldEnvironment", true, false) as WorldEnvironment
		rain = root.find_child("RainParticles", true, false) as GPUParticles3D
		player = root.find_child("Player", true, false) as Node3D
		http = root.find_child("HTTPRequest", true, false) as HTTPRequest
	if not sun:
		sun = find_child("DirectionalLight3D", true, false) as DirectionalLight3D
	if not world_env:
		world_env = find_child("WorldEnvironment", true, false) as WorldEnvironment
	if not rain:
		rain = find_child("RainParticles", true, false) as GPUParticles3D
	if not player:
		player = find_child("Player", true, false) as Node3D
	if not http:
		http = find_child("HTTPRequest", true, false) as HTTPRequest
	_bake_cloud_texture()
	_build_3d_stars()
	_build_sun_and_rays()
	_build_realistic_moon()
	_build_lightning()
	_setup_sky_clouds()
	_setup_particles(false)
	if rain:
		rain.amount_ratio = 0.0
		rain.emitting = false
	_build_f1_menu()
	_update_moon_astronomy()
	current_weather = Weather.CUMULUS
	current_cloud_type = CloudType.CUMULUS
	game_hour = 5.45
	_update_smooth_atmosphere(1.0)
	if http:
		if not http.request_completed.is_connected(_on_weather):
			http.request_completed.connect(_on_weather)
		_request_karamken_weather()

# Бесшовная текстура облаков: сумма синусов с целыми частотами.
# Запекается один раз, шейдер неба больше не считает синусы на пиксель.
func _bake_cloud_texture() -> void:
	var size: int = 192
	var terms := [
		[1, 0, 1.0], [0, 1, 1.0], [2, 1, 0.72], [1, 2, 0.72],
		[3, 2, 0.46], [2, 3, 0.46], [5, 4, 0.26], [4, 6, 0.26]
	]
	var fields: Array = []
	for c in range(2):
		var rng := RandomNumberGenerator.new()
		rng.seed = 771203 + c * 4409
		var harm: Array = []
		var amp_sum: float = 0.0
		for t in terms:
			var amp: float = float(t[2])
			harm.append([float(t[0]), float(t[1]), rng.randf_range(0.0, TAU), amp])
			amp_sum += amp
		var field := PackedFloat32Array()
		field.resize(size * size)
		var inv: float = TAU / float(size)
		for z in range(size):
			var fz: float = float(z)
			for x in range(size):
				var fx: float = float(x)
				var v: float = 0.0
				for h in harm:
					v += sin((float(h[0]) * fx + float(h[1]) * fz) * inv + float(h[2])) * float(h[3])
				field[z * size + x] = clampf(v / amp_sum * 0.5 + 0.5, 0.0, 1.0)
		fields.append(field)
	var img := Image.create(size, size, false, Image.FORMAT_RGBA8)
	for z in range(size):
		for x in range(size):
			var i: int = z * size + x
			img.set_pixel(x, z, Color(fields[0][i], fields[1][i], 0.0, 1.0))
	cloud_tex = ImageTexture.create_from_image(img)
	print("=== ПОГОДА: облака запечены | видимость %.0f-%.0f м | объёмный туман %s ===" % [
		clear_fog_begin_m, clear_fog_end_m,
		"ВКЛ" if enable_volumetric_fog else "ВЫКЛ"])

func _build_lightning() -> void:
	lightning_light = OmniLight3D.new()
	lightning_light.light_color = Color(0.72, 0.86, 1.0)
	lightning_light.light_energy = 0.0
	lightning_light.omni_range = 450.0
	lightning_light.position = Vector3(0, 65, -80)
	add_child(lightning_light)

func _build_realistic_moon() -> void:
	moon_visual = MeshInstance3D.new()
	moon_visual.custom_aabb = AABB(Vector3(-30000, -30000, -30000), Vector3(60000, 60000, 60000))
	add_child(moon_visual)
	var quad := QuadMesh.new()
	quad.size = Vector2(2100.0, 2100.0)
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode unshaded, blend_mix, depth_draw_never, cull_disabled, fog_disabled;
uniform float phase_angle = 0.0;
uniform float moon_alpha : hint_range(0.0, 1.0) = 0.0;
float hash(vec2 p) { return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453123); }
float noise(vec2 p) {
	vec2 i = floor(p); vec2 f = fract(p); vec2 u = f * f * (3.0 - 2.0 * f);
	return mix(mix(hash(i), hash(i + vec2(1.0, 0.0)), u.x), mix(hash(i + vec2(0.0, 1.0)), hash(i + vec2(1.0, 1.0)), u.x), u.y);
}
float fbm(vec2 p) {
	float v = 0.0; float a = 0.5;
	for (int i = 0; i < 3; i++) { v += a * noise(p); p *= 2.12; a *= 0.5; }
	return v;
}
void vertex() {
	mat4 mv = VIEW_MATRIX * MODEL_MATRIX;
	mv[0] = vec4(length(MODEL_MATRIX[0].xyz), 0.0, 0.0, 0.0);
	mv[1] = vec4(0.0, length(MODEL_MATRIX[1].xyz), 0.0, 0.0);
	mv[2] = vec4(0.0, 0.0, length(MODEL_MATRIX[2].xyz), 0.0);
	MODELVIEW_MATRIX = mv;
}
void fragment() {
	vec2 uv = UV * 2.0 - 1.0;
	float d = length(uv);
	float r_disc = 0.44;
	float inner_halo = exp(-max(0.0, d - r_disc) * 7.5) * 0.45;
	float outer_halo = exp(-d * 3.4) * 0.25;
	float total_halo = (inner_halo + outer_halo) * smoothstep(1.0, r_disc, d);
	if (d > r_disc) {
		ALBEDO = vec3(0.78, 0.88, 1.05) * (total_halo * 1.7);
		ALPHA = clamp(total_halo * moon_alpha, 0.0, 1.0);
	} else {
		vec2 disc_uv = uv / r_disc;
		float z = sqrt(max(0.0, 1.0 - dot(disc_uv, disc_uv)));
		vec3 n = normalize(vec3(disc_uv.x, disc_uv.y, z));
		vec3 sun_dir = normalize(vec3(sin(phase_angle), 0.16, cos(phase_angle)));
		float lit = smoothstep(-0.06, 0.10, dot(n, sun_dir));
		float maria = fbm(disc_uv * 2.2 + vec2(1.9, 3.4));
		float craters = fbm(disc_uv * 11.0 + vec2(4.2, 2.7));
		float surface = mix(0.58, 1.08, smoothstep(0.35, 0.68, maria)) * (0.85 + 0.22 * craters);
		float limb = pow(z, 0.24);
		vec3 col = mix(vec3(0.04, 0.06, 0.11) * surface * limb, vec3(1.18, 1.15, 1.04) * surface * limb * 2.25, lit);
		ALBEDO = col;
		ALPHA = smoothstep(r_disc, r_disc - 0.012, d) * moon_alpha;
	}
}
"""
	moon_mat = ShaderMaterial.new()
	moon_mat.shader = sh
	quad.material = moon_mat
	moon_visual.mesh = quad
	moon_visual.visible = false

func _build_sun_and_rays() -> void:
	sun_visual = MeshInstance3D.new()
	sun_visual.custom_aabb = AABB(Vector3(-30000, -30000, -30000), Vector3(60000, 60000, 60000))
	add_child(sun_visual)
	var quad := QuadMesh.new()
	quad.size = Vector2(9500.0, 9500.0)
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode unshaded, blend_add, depth_draw_never, cull_disabled, fog_disabled;
uniform vec3 sun_tint : source_color = vec3(0.98, 0.94, 0.84);
uniform float sun_strength : hint_range(0.0, 2.0) = 1.0;
uniform float cloud_cover : hint_range(0.0, 1.0) = 0.0;
void vertex() {
	mat4 mv = VIEW_MATRIX * MODEL_MATRIX;
	mv[0] = vec4(length(MODEL_MATRIX[0].xyz), 0.0, 0.0, 0.0);
	mv[1] = vec4(0.0, length(MODEL_MATRIX[1].xyz), 0.0, 0.0);
	mv[2] = vec4(0.0, 0.0, length(MODEL_MATRIX[2].xyz), 0.0);
	MODELVIEW_MATRIX = mv;
}
void fragment() {
	vec2 uv = UV * 2.0 - 1.0;
	float d = length(uv);
	float disc = smoothstep(0.11, 0.085, d) * mix(1.0, 0.28, cloud_cover);
	float inner_halo = exp(-d * 7.5) * 0.34;
	float outer_halo = exp(-d * 3.1) * 0.12 * (1.0 - cloud_cover * 0.55);
	float total_light = (disc * 1.35 + inner_halo + outer_halo) * smoothstep(1.0, 0.18, d) * sun_strength;
	ALBEDO = sun_tint * total_light;
	ALPHA = clamp(total_light, 0.0, 1.0);
}
"""
	sun_mat = ShaderMaterial.new()
	sun_mat.shader = sh
	quad.material = sun_mat
	sun_visual.mesh = quad

func _setup_sky_clouds() -> void:
	if not world_env:
		return
	if world_env.environment == null:
		world_env.environment = Environment.new()
	var env := world_env.environment
	env.background_mode = Environment.BG_SKY
	if env.sky == null:
		env.sky = Sky.new()
	var sh := Shader.new()
	sh.code = """
shader_type sky;
uniform sampler2D cloud_tex : filter_linear, repeat_enable;
uniform vec3 top_color : source_color = vec3(0.28, 0.45, 0.66);
uniform vec3 horizon_color : source_color = vec3(0.66, 0.74, 0.80);
uniform vec3 cloud_lit_color : source_color = vec3(0.84, 0.86, 0.86);
uniform vec3 cloud_shade_color : source_color = vec3(0.54, 0.59, 0.65);
uniform float cloud_amount : hint_range(0.0, 1.0) = 0.55;
uniform float cloud_opacity : hint_range(0.0, 1.0) = 0.72;
uniform vec2 cloud_offset = vec2(0.0);
void sky() {
	vec3 d = normalize(EYEDIR);
	float h = clamp(d.y, 0.0, 1.0);
	vec3 col = mix(horizon_color, top_color, pow(h, 0.56));
	if (d.y > 0.005) {
		vec2 cuv = (d.xz / (d.y + 0.24)) * 0.42 + cloud_offset;
		vec4 c = texture(cloud_tex, cuv);
		vec4 cf = texture(cloud_tex, cuv * 3.1 + vec2(0.37, 0.61));
		float strata = c.r;
		float fine = cf.g;
		float thresh = mix(0.68, 0.22, cloud_amount);
		float mask = smoothstep(thresh, thresh + 0.22, strata * 0.76 + fine * 0.24) * smoothstep(0.005, 0.14, d.y);
		float shade = smoothstep(0.28, 0.78, fine * 0.65 + strata * 0.35);
		vec3 c_col = mix(cloud_shade_color, cloud_lit_color, shade);
		col = mix(col, c_col, mask * cloud_opacity);
	}
	COLOR = max(col, vec3(0.0));
}
"""
	sky_shader_mat = ShaderMaterial.new()
	sky_shader_mat.shader = sh
	if cloud_tex:
		sky_shader_mat.set_shader_parameter("cloud_tex", cloud_tex)
	env.sky.sky_material = sky_shader_mat

func _build_3d_stars() -> void:
	stars_dome = MultiMeshInstance3D.new()
	stars_dome.custom_aabb = AABB(Vector3(-30000, -30000, -30000), Vector3(60000, 60000, 60000))
	add_child(stars_dome)
	var quad := QuadMesh.new()
	quad.size = Vector2(140.0, 140.0)
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode unshaded, blend_add, depth_draw_never, cull_disabled, fog_disabled;
uniform float star_alpha : hint_range(0.0, 1.0) = 0.0;
void vertex() {
	mat4 mv = VIEW_MATRIX * MODEL_MATRIX;
	mv[0] = vec4(length(MODEL_MATRIX[0].xyz), 0.0, 0.0, 0.0);
	mv[1] = vec4(0.0, length(MODEL_MATRIX[1].xyz), 0.0, 0.0);
	mv[2] = vec4(0.0, 0.0, length(MODEL_MATRIX[2].xyz), 0.0);
	MODELVIEW_MATRIX = mv;
}
void fragment() {
	vec2 uv = UV * 2.0 - 1.0;
	float d = length(uv);
	float core = exp(-d * d * 68.0) + exp(-d * 6.5) * 0.25;
	float cross_rays = (exp(-abs(uv.x) * 34.0) * exp(-abs(uv.y) * 4.5) + exp(-abs(uv.y) * 34.0) * exp(-abs(uv.x) * 4.5)) * 0.28;
	float seed = COLOR.r * 53.0 + COLOR.g * 37.0 + COLOR.b * 19.0;
	float twinkle = 0.86 + 0.14 * sin(TIME * (0.8 + fract(seed) * 1.1) + seed * 12.0);
	ALBEDO = COLOR.rgb * (2.1 * twinkle * star_alpha);
	ALPHA = clamp((core + cross_rays) * twinkle * smoothstep(1.0, 0.08, d) * star_alpha, 0.0, 1.0);
}
"""
	star_mat = ShaderMaterial.new()
	star_mat.shader = sh
	quad.material = star_mat
	var catalog := [
		[2.53, 89.26, 2.2, 1.0, 0.96, 0.86], [17.54, 86.59, 1.1, 0.92, 0.96, 1.0], [16.77, 82.04, 1.1, 0.92, 0.96, 1.0],
		[14.85, 74.16, 1.9, 1.0, 0.82, 0.62], [11.06, 61.75, 2.1, 1.0, 0.88, 0.72], [11.03, 56.38, 1.8, 0.92, 0.96, 1.0],
		[12.90, 55.96, 2.0, 0.92, 0.96, 1.0], [13.79, 49.31, 1.9, 0.84, 0.92, 1.0], [0.15, 59.15, 1.7, 1.0, 0.94, 0.84],
		[0.68, 56.54, 1.8, 1.0, 0.86, 0.68], [5.92, 7.41, 2.3, 1.0, 0.70, 0.48], [5.24, -8.20, 2.4, 0.80, 0.89, 1.0],
		[6.75, -16.72, 2.7, 0.86, 0.94, 1.0], [7.66, 5.23, 2.2, 1.0, 0.96, 0.86], [5.28, 46.00, 2.3, 1.0, 0.94, 0.76],
		[18.62, 38.78, 2.3, 0.88, 0.94, 1.0], [20.69, 45.28, 2.1, 0.90, 0.95, 1.0], [19.85, 8.87, 2.0, 0.95, 0.96, 1.0],
		[14.26, 19.18, 2.3, 1.0, 0.82, 0.60]
	]
	var bg_count: int = maxi(200, star_count)
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_colors = true
	mm.mesh = quad
	mm.instance_count = bg_count + catalog.size()
	var r: float = 20000.0
	var gp_normal := Vector3(0.32, 0.85, -0.41).normalized()
	var rng := RandomNumberGenerator.new()
	rng.seed = 424242
	for i in range(bg_count):
		var z: float = rng.randf_range(-1.0, 1.0)
		var theta: float = rng.randf_range(0.0, TAU)
		var dir := Vector3(sqrt(max(0.0, 1.0 - z * z)) * cos(theta), z, sqrt(max(0.0, 1.0 - z * z)) * sin(theta))
		if i % 2 == 0:
			dir = (dir - gp_normal * dir.dot(gp_normal) * 0.72).normalized()
		var s: float = pow(rng.randf(), 3.4) * 0.55 + 0.14
		mm.set_instance_transform(i, Transform3D(Basis().scaled(Vector3(s, s, s)), dir * r))
		var dim: float = rng.randf_range(0.45, 0.85)
		mm.set_instance_color(i, Color(0.80 * dim, 0.88 * dim, 1.0 * dim) if i % 3 == 0 else Color(1.0 * dim, 0.95 * dim, 0.85 * dim))
	for j in range(catalog.size()):
		var st: Array = catalog[j]
		var ra: float = deg_to_rad(float(st[0]) * 15.0)
		var dec: float = deg_to_rad(float(st[1]))
		var pos := Vector3(r * cos(dec) * cos(ra), r * sin(dec), r * cos(dec) * sin(ra))
		var sc: float = float(st[2])
		mm.set_instance_transform(bg_count + j, Transform3D(Basis().scaled(Vector3(sc, sc, sc)), pos))
		mm.set_instance_color(bg_count + j, Color(float(st[3]), float(st[4]), float(st[5])))
	stars_dome.multimesh = mm
	stars_dome.visible = false
	_update_sky_astronomy()

func _update_sky_astronomy() -> void:
	if not stars_dome:
		return
	var jd: float = Time.get_unix_time_from_system() / 86400.0 + 2440587.5
	var lst_deg: float = fmod(fmod(280.46061837 + 360.98564736629 * (jd - 2451545.0), 360.0) + longitude + 360.0, 360.0)
	stars_dome.transform.basis = Basis().rotated(Vector3.UP, deg_to_rad(-lst_deg)).rotated(Vector3.RIGHT, deg_to_rad(-(90.0 - latitude)))

func _update_moon_astronomy() -> void:
	if not moon_visual or not moon_mat:
		return
	var unix_now: float = Time.get_unix_time_from_system()
	var cycle: float = fmod((unix_now - 947182440.0) / 86400.0 / 29.53058867, 1.0)
	if cycle < 0.0:
		cycle += 1.0
	var illum_pct: int = int(roundf((1.0 - cos(cycle * TAU)) * 50.0))
	var phase_name := "Новолуние"
	if cycle > 0.03 and cycle < 0.22:
		phase_name = "Растущий серп"
	elif cycle >= 0.22 and cycle <= 0.28:
		phase_name = "Первая четверть"
	elif cycle > 0.28 and cycle < 0.47:
		phase_name = "Растущая Луна"
	elif cycle >= 0.47 and cycle <= 0.53:
		phase_name = "Полнолуние"
	elif cycle > 0.53 and cycle < 0.72:
		phase_name = "Убывающая Луна"
	elif cycle >= 0.72 and cycle <= 0.78:
		phase_name = "Последняя четверть"
	elif cycle > 0.78 and cycle < 0.97:
		phase_name = "Убывающий серп"
	moon_summary_text = "Луна: %s (%d%%)" % [phase_name, illum_pct]
	var cam := get_viewport().get_camera_3d()
	var origin := cam.global_position if cam else Vector3.ZERO
	var cur_ma = moon_mat.get_shader_parameter("moon_alpha")
	var alpha_val: float = float(cur_ma) if cur_ma != null else 0.0
	if not is_karamken_mode:
		moon_mat.set_shader_parameter("phase_angle", 0.0)
		moon_visual.global_position = origin + Vector3(0.22, 0.42, -0.88).normalized() * 19500.0
		moon_visual.visible = alpha_val > 0.01
		return
	moon_mat.set_shader_parameter("phase_angle", (cycle - 0.5) * TAU)
	var d: float = (unix_now / 86400.0 + 2440587.5) - 2451545.0
	var moon_lon: float = deg_to_rad(fmod(218.316 + 13.176396 * d, 360.0))
	var moon_lat: float = deg_to_rad(5.128 * sin(deg_to_rad(93.272 + 13.229350 * d)))
	var obliq: float = deg_to_rad(23.439 - 0.0000004 * d)
	var ra: float = atan2(sin(moon_lon) * cos(obliq) - tan(moon_lat) * sin(obliq), cos(moon_lon))
	var dec: float = asin(sin(moon_lat) * cos(obliq) + cos(moon_lat) * cos(obliq) * sin(moon_lon))
	var lst: float = deg_to_rad(fmod(fmod(280.46061837 + 360.98564736629 * d, 360.0) + longitude + 360.0, 360.0))
	var ha: float = lst - ra
	var lat_r: float = deg_to_rad(latitude)
	var alt: float = asin(clampf(sin(dec) * sin(lat_r) + cos(dec) * cos(lat_r) * cos(ha), -1.0, 1.0))
	var az: float = atan2(-sin(ha), tan(dec) * cos(lat_r) - sin(lat_r) * cos(ha))
	moon_visual.global_position = origin + Vector3(cos(alt) * sin(az), sin(alt), -cos(alt) * cos(az)).normalized() * 19500.0
	moon_visual.visible = (alpha_val > 0.01) and (alt > -0.05)

func _request_karamken_weather() -> void:
	if not http:
		return
	if http.get_http_client_status() != HTTPClient.STATUS_DISCONNECTED:
		http.cancel_request()
	var url := "https://api.open-meteo.com/v1/forecast?latitude=%s&longitude=%s&current=temperature_2m,weather_code,wind_speed_10m,is_day&timezone=auto" % [latitude, longitude]
	http.request(url)

func _on_weather(_res: int, code_http: int, _h: PackedStringArray, body: PackedByteArray) -> void:
	if code_http != 200:
		weather_summary_text = "пос. Карамкен (офлайн):\nТемпература: -22.0 °C\nПогода: Облачно"
		return
	var json = JSON.parse_string(body.get_string_from_utf8())
	if json == null or not (json is Dictionary) or not json.has("current"):
		return
	var cur: Dictionary = json["current"]
	live_code = int(cur.get("weather_code", 3))
	live_temp = float(cur.get("temperature_2m", -22.0))
	live_wind = float(cur.get("wind_speed_10m", 0.0))
	live_is_day = int(cur.get("is_day", 1)) == 1
	var time_iso: String = str(cur.get("time", "T12:00"))
	if "T" in time_iso:
		live_hour = int(time_iso.split("T")[1].split(":")[0])
	data_loaded = true
	var desc := "Ясно"
	if live_code >= 95:
		desc = "Гроза"
	elif live_code >= 71 and live_code <= 86:
		desc = "Снегопад"
	elif (live_code >= 51 and live_code <= 67) or (live_code >= 80 and live_code <= 82):
		desc = "Дождь"
	elif live_code == 45 or live_code == 48:
		desc = "Туман"
	elif live_code == 3:
		desc = "Пасмурно (тучи)"
	elif live_code == 1 or live_code == 2:
		desc = "Кучевые облака"
	weather_summary_text = "пос. Карамкен (сейчас):\nТемпература: %s °C\nПогода: %s\nВетер: %s км/ч | %s" % [
		live_temp, desc, live_wind, "День" if live_is_day else "Ночь"]
	if is_karamken_mode:
		_sync_karamken_state()

func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo and event.keycode == KEY_F1:
		if menu_panel:
			menu_panel.visible = not menu_panel.visible
			Input.mouse_mode = Input.MOUSE_MODE_VISIBLE if menu_panel.visible else Input.MOUSE_MODE_CAPTURED

func _build_f1_menu() -> void:
	var layer := CanvasLayer.new()
	layer.layer = 80
	add_child(layer)
	menu_panel = PanelContainer.new()
	menu_panel.visible = false
	menu_panel.position = Vector2(30, 30)
	layer.add_child(menu_panel)
	var margin := MarginContainer.new()
	for s: String in ["margin_left", "margin_right", "margin_top", "margin_bottom"]:
		margin.add_theme_constant_override(s, 15)
	menu_panel.add_child(margin)
	var hbox := HBoxContainer.new()
	hbox.add_theme_constant_override("separation", 24)
	margin.add_child(hbox)
	var left := VBoxContainer.new()
	left.add_theme_constant_override("separation", 5)
	hbox.add_child(left)
	var title := Label.new()
	title.text = "МЕТЕОУСЛОВИЯ (F1)"
	left.add_child(title)
	_add_btn(left, "☀ Ясно (перистые облака)", func() -> void: _set_manual(13.0, Weather.CLEAR, CloudType.CIRRUS))
	_add_btn(left, "⛅ Пышные кучевые облака", func() -> void: _set_manual(13.0, Weather.CUMULUS, CloudType.CUMULUS))
	_add_btn(left, "🌅 Багровый рассвет", func() -> void: _set_manual(5.7, Weather.CUMULUS, CloudType.CUMULUS))
	_add_btn(left, "🌇 Огненный закат", func() -> void: _set_manual(19.1, Weather.CUMULUS, CloudType.CUMULUS))
	_add_btn(left, "✨ Звёздное небо и Луна", func() -> void: _set_manual(1.5, Weather.CLEAR, CloudType.CIRRUS))
	_add_btn(left, "⛈ Штормовые тучи", func() -> void: _set_manual(13.0 if (game_hour < 6.0 or game_hour >= 19.5) else game_hour, Weather.OVERCAST, CloudType.STORM))
	_add_btn(left, "⚡ Гроза с молниями", func() -> void: _set_manual(game_hour, Weather.THUNDERSTORM, CloudType.STORM))
	_add_btn(left, "🌫 Туман", func() -> void: _set_manual(game_hour, Weather.FOGGY, current_cloud_type))
	_add_btn(left, "🌧 Дождь", func() -> void: _set_manual(game_hour, Weather.RAINY, CloudType.STORM))
	_add_btn(left, "❄ Снегопад", func() -> void: _set_manual(game_hour, Weather.SNOWY, CloudType.STORM))
	_add_btn(left, "⛄ Сугробы / Лето", func() -> void: _set_winter(not is_winter))
	var right := VBoxContainer.new()
	right.add_theme_constant_override("separation", 10)
	hbox.add_child(right)
	karamken_label = Label.new()
	karamken_label.text = weather_summary_text
	right.add_child(karamken_label)
	auto_btn = Button.new()
	auto_btn.text = "🔄 Авто-цикл: ВКЛ"
	auto_btn.pressed.connect(func() -> void: _set_auto_cycle(not auto_cycle_enabled))
	right.add_child(auto_btn)
	fog_btn = Button.new()
	fog_btn.text = "🌫 Объёмный туман: ВЫКЛ (дорого)"
	fog_btn.pressed.connect(func() -> void:
		enable_volumetric_fog = not enable_volumetric_fog
		fog_btn.text = "🌫 Объёмный туман: ВКЛ (дорого)" if enable_volumetric_fog else "🌫 Объёмный туман: ВЫКЛ (дорого)")
	right.add_child(fog_btn)
	glow_btn = Button.new()
	glow_btn.text = "✨ Свечение: ВЫКЛ"
	glow_btn.pressed.connect(func() -> void:
		enable_glow = not enable_glow
		glow_btn.text = "✨ Свечение: ВКЛ" if enable_glow else "✨ Свечение: ВЫКЛ")
	right.add_child(glow_btn)
	_add_btn(right, "🌍 Применить погоду Карамкена", _apply_karamken_live)

func _add_btn(parent: Control, text: String, cb: Callable) -> void:
	var b := Button.new()
	b.text = text
	b.focus_mode = Control.FOCUS_NONE
	b.pressed.connect(cb)
	parent.add_child(b)

func _set_auto_cycle(enabled: bool) -> void:
	auto_cycle_enabled = enabled
	if auto_btn:
		auto_btn.text = "🔄 Авто-цикл: ВКЛ" if enabled else "⏸ Авто-цикл: ПАУЗА"

func _set_manual(h: float, w: Weather, c: CloudType) -> void:
	_set_auto_cycle(false)
	is_karamken_mode = false
	game_hour = h
	current_weather = w
	current_cloud_type = c

func _sync_karamken_state() -> void:
	_set_winter(live_temp <= 0.0)
	if live_code >= 95:
		current_weather = Weather.THUNDERSTORM
		current_cloud_type = CloudType.STORM
	elif live_code >= 71 and live_code <= 86:
		current_weather = Weather.SNOWY
		current_cloud_type = CloudType.STORM
	elif (live_code >= 51 and live_code <= 67) or (live_code >= 80 and live_code <= 82):
		current_weather = Weather.RAINY
		current_cloud_type = CloudType.STORM
	elif live_code == 45 or live_code == 48:
		current_weather = Weather.FOGGY
		current_cloud_type = CloudType.CIRRUS
	elif live_code == 3:
		current_weather = Weather.OVERCAST
		current_cloud_type = CloudType.STORM
	elif live_code == 1 or live_code == 2:
		current_weather = Weather.CUMULUS
		current_cloud_type = CloudType.CUMULUS
	else:
		current_weather = Weather.CLEAR
		current_cloud_type = CloudType.CIRRUS
	if data_loaded:
		game_hour = float(live_hour)
	else:
		var lt := Time.get_time_dict_from_system()
		game_hour = float(lt["hour"]) + float(lt["minute"]) / 60.0

func _apply_karamken_live() -> void:
	_set_auto_cycle(false)
	is_karamken_mode = true
	if not data_loaded:
		_request_karamken_weather()
	_sync_karamken_state()

func _pick_next_realistic_weather() -> void:
	var r := randf()
	match current_weather:
		Weather.CLEAR:
			current_weather = Weather.CUMULUS if r < 0.78 else Weather.FOGGY
			current_cloud_type = CloudType.CUMULUS if current_weather == Weather.CUMULUS else CloudType.CIRRUS
			weather_timer = randf_range(40.0, 65.0)
		Weather.CUMULUS:
			current_weather = Weather.OVERCAST if r < 0.65 else Weather.CLEAR
			current_cloud_type = CloudType.STORM if current_weather == Weather.OVERCAST else CloudType.CIRRUS
			weather_timer = randf_range(40.0, 70.0)
		Weather.OVERCAST:
			if r < 0.50:
				current_weather = Weather.SNOWY if is_winter else Weather.RAINY
			elif r < 0.72 and not is_winter:
				current_weather = Weather.THUNDERSTORM
			else:
				current_weather = Weather.CUMULUS
				current_cloud_type = CloudType.CUMULUS
			weather_timer = randf_range(40.0, 70.0)
		Weather.RAINY, Weather.SNOWY, Weather.THUNDERSTORM:
			current_weather = Weather.OVERCAST if r < 0.65 else Weather.FOGGY
			weather_timer = randf_range(40.0, 65.0)
		Weather.FOGGY:
			current_weather = Weather.CLEAR if r < 0.55 else Weather.CUMULUS
			current_cloud_type = CloudType.CIRRUS if current_weather == Weather.CLEAR else CloudType.CUMULUS
			weather_timer = randf_range(45.0, 75.0)

func _update_smooth_atmosphere(dt_step: float) -> void:
	var is_storm_w := (current_weather == Weather.OVERCAST or current_weather == Weather.THUNDERSTORM or current_weather == Weather.RAINY or current_weather == Weather.SNOWY)
	storm_factor = move_toward(storm_factor, 1.0 if is_storm_w else 0.0, dt_step)
	var s_curve := smoothstep(0.0, 1.0, storm_factor)
	cumulus_factor = move_toward(cumulus_factor, 1.0 if (current_cloud_type == CloudType.CUMULUS or is_storm_w) else 0.0, dt_step * 0.9)
	var c_curve := smoothstep(0.0, 1.0, cumulus_factor)
	fog_factor = move_toward(fog_factor, 1.0 if current_weather == Weather.FOGGY else (0.38 if (current_weather == Weather.RAINY or current_weather == Weather.SNOWY or current_weather == Weather.THUNDERSTORM) else 0.0), dt_step * 0.75)
	var f_curve := smoothstep(0.0, 1.0, fog_factor)
	wind_factor = move_toward(wind_factor, 1.0 if current_weather == Weather.THUNDERSTORM else (0.55 if is_storm_w else (0.28 if current_cloud_type == CloudType.CUMULUS else 0.12)), dt_step)
	var sun_alt_deg: float = maxf(sin(((game_hour - 5.5) / 14.0) * PI) * 56.0, -18.0)
	var rise_w := smoothstep(-6.0, 1.5, sun_alt_deg) * (1.0 - smoothstep(6.0, 22.0, sun_alt_deg)) * (1.0 if game_hour < 12.5 else 0.0)
	var set_w := smoothstep(-6.0, 1.5, sun_alt_deg) * (1.0 - smoothstep(6.0, 22.0, sun_alt_deg)) * (1.0 if game_hour >= 12.5 else 0.0)
	var night_w := 1.0 - smoothstep(-8.0, 2.0, sun_alt_deg)
	var day_w := clampf(1.0 - rise_w - set_w - night_w, 0.0, 1.0)
	var day_e: float = 0.75 if is_winter else 1.15
	var top_c := (Color(0.24, 0.42, 0.64) * day_w + Color(0.14, 0.22, 0.44) * rise_w + Color(0.09, 0.13, 0.30) * set_w + Color(0.006, 0.012, 0.032) * night_w).lerp(Color(0.11, 0.15, 0.21).lerp(Color(0.004, 0.007, 0.018), night_w), s_curve * 0.90)
	var hor_c := (Color(0.62, 0.72, 0.80) * day_w + Color(0.92, 0.58, 0.36) * rise_w + Color(0.90, 0.38, 0.20) * set_w + Color(0.022, 0.040, 0.088) * night_w).lerp(Color(0.32, 0.38, 0.45).lerp(Color(0.015, 0.025, 0.048), night_w), s_curve * 0.90)
	var cld_lit := (Color(0.84, 0.86, 0.86) * day_w + Color(0.94, 0.58, 0.46) * rise_w + Color(0.90, 0.36, 0.30) * set_w + Color(0.08, 0.11, 0.16) * night_w).lerp(Color(0.46, 0.52, 0.58).lerp(Color(0.06, 0.09, 0.14), night_w), s_curve * 0.92)
	var cld_shade := (Color(0.54, 0.59, 0.65) * day_w + Color(0.52, 0.36, 0.34) * rise_w + Color(0.42, 0.24, 0.24) * set_w + Color(0.04, 0.06, 0.10) * night_w).lerp(Color(0.22, 0.27, 0.33).lerp(Color(0.03, 0.04, 0.08), night_w), s_curve * 0.94)
	var sun_col := Color(0.98, 0.94, 0.86) * day_w + Color(0.98, 0.65, 0.38) * rise_w + Color(0.98, 0.42, 0.22) * set_w + Color(0.32, 0.44, 0.78) * night_w
	var sun_energy: float = lerpf(day_e * day_w + 0.78 * rise_w + 0.85 * set_w + 0.14 * night_w, (day_e * day_w + 0.14 * night_w) * 0.32, s_curve)
	var amb_energy: float = lerpf(0.75 * day_w + 0.58 * rise_w + 0.52 * set_w + 0.22 * night_w, (0.75 * day_w + 0.22 * night_w) * 0.65, s_curve)
	var sun_vis: float = lerpf((0.95 * day_w + 1.25 * rise_w + 1.32 * set_w) * smoothstep(-6.5, 1.5, sun_alt_deg), 0.0, s_curve * 0.82)
	if sun:
		sun.light_energy = sun_energy + lightning_flash * 1.6
		sun.light_color = sun_col.lerp(Color(0.75, 0.88, 1.0), clampf(lightning_flash, 0.0, 1.0))
		sun.rotation_degrees.x = -sun_alt_deg
		sun.rotation_degrees.y = lerpf(85.0, -125.0, clampf((game_hour - 4.5) / 16.0, 0.0, 1.0))
		sun.shadow_enabled = true
		sun.shadow_blur = 1.2
		if is_equal_approx(sun.directional_shadow_max_distance, 160.0):
			sun.directional_shadow_max_distance = shadow_distance
	if sun_mat:
		sun_mat.set_shader_parameter("sun_tint", sun_col)
		sun_mat.set_shader_parameter("sun_strength", sun_vis * (1.0 - f_curve * 0.85))
		sun_mat.set_shader_parameter("cloud_cover", lerpf(0.20, 0.95, maxf(c_curve * 0.45, s_curve)))
	if moon_mat:
		moon_mat.set_shader_parameter("moon_alpha", clampf(night_w * lerpf(1.0, 0.16, s_curve) * (1.0 - f_curve * 0.9), 0.0, 1.0))
	if star_mat:
		var sv := night_w * (1.0 - s_curve) * (1.0 - f_curve) * (1.0 - c_curve * 0.45)
		star_mat.set_shader_parameter("star_alpha", clampf(sv, 0.0, 1.0))
		if stars_dome:
			stars_dome.visible = sv > 0.01
	if sky_shader_mat:
		var flash := clampf(lightning_flash * 0.45, 0.0, 1.0)
		sky_shader_mat.set_shader_parameter("top_color", top_c)
		sky_shader_mat.set_shader_parameter("horizon_color", hor_c.lerp(Color(0.75, 0.86, 0.98), flash))
		sky_shader_mat.set_shader_parameter("cloud_lit_color", cld_lit.lerp(Color(0.95, 0.98, 1.0), flash))
		sky_shader_mat.set_shader_parameter("cloud_shade_color", cld_shade)
		sky_shader_mat.set_shader_parameter("cloud_amount", clampf(0.18 + c_curve * 0.42 + s_curve * 0.40, 0.0, 1.0))
		sky_shader_mat.set_shader_parameter("cloud_opacity", clampf(lerpf(0.42, 0.90, maxf(c_curve * 0.45, s_curve)) * (1.0 - night_w * 0.55), 0.0, 0.94))
	if world_env and world_env.environment:
		var env := world_env.environment
		env.background_mode = Environment.BG_SKY
		env.glow_enabled = enable_glow
		if enable_glow:
			env.glow_hdr_threshold = 1.25
			env.glow_intensity = 0.45
			env.glow_bloom = 0.18
		# ДАЛЬНОСТЬ ВИДИМОСТИ. В ЯСНУЮ ПОГОДУ ТУМАН НАЧИНАЕТСЯ ДАЛЕКО
		# И РАСТЁТ МЕДЛЕННО, ПОЭТОМУ СОПКИ НЕ БЕЛЕЮТ И ВИДНО ДО ГОРИЗОНТА.
		env.fog_mode = Environment.FOG_MODE_DEPTH
		env.fog_depth_curve = lerpf(clear_fog_curve, 1.0, f_curve)
		env.fog_depth_begin = lerpf(clear_fog_begin_m, 3.0, f_curve)
		env.fog_depth_end = lerpf(clear_fog_end_m, 32.0, f_curve)
		env.fog_sky_affect = lerpf(0.35, 0.92, smoothstep(0.15, 0.95, f_curve))
		var fog_col := hor_c.lerp(Color(0.75, 0.88, 1.0), clampf(lightning_flash * 0.6, 0.0, 1.0))
		# СДВИГ В СЕРО-СИНИЙ СЛАНЕЦ: ДАЛЬНИЕ ГОРЫ СТАНОВЯТСЯ СИЗЫМИ, А НЕ БЕЛЫМИ
		fog_col = fog_col.lerp(Color(0.42, 0.50, 0.60), fog_darken * (1.0 - f_curve))
		env.fog_light_color = fog_col
		env.fog_enabled = true
		env.ambient_light_energy = amb_energy + lightning_flash * 1.2
		var god_rays_w := clampf((rise_w + set_w) * (1.0 - s_curve * 0.8) + f_curve * 0.6, 0.0, 1.0)
		env.volumetric_fog_enabled = enable_volumetric_fog and god_rays_w > 0.01
		if env.volumetric_fog_enabled:
			env.volumetric_fog_density = god_rays_w * 0.022
			env.volumetric_fog_albedo = sun_col.lerp(Color(1.0, 0.88, 0.72), 0.5)
			env.volumetric_fog_anisotropy = 0.74
			env.volumetric_fog_length = 90.0
			env.volumetric_fog_sky_affect = 0.14
	if rain:
		var want_p := (current_weather == Weather.RAINY or current_weather == Weather.SNOWY or current_weather == Weather.THUNDERSTORM)
		var need_s := (current_weather == Weather.SNOWY)
		if want_p and active_precip_is_snow != need_s and precip_factor < 0.02:
			active_precip_is_snow = need_s
			_setup_particles(need_s)
		precip_factor = move_toward(precip_factor, 1.0 if (want_p and active_precip_is_snow == need_s) else 0.0, dt_step * 0.65)
		var p_c := smoothstep(0.0, 1.0, precip_factor)
		rain.amount_ratio = p_c
		if precip_mat:
			precip_mat.albedo_color.a = p_c * (0.85 if active_precip_is_snow else 0.45)
		rain.emitting = p_c > 0.005

func _find_terrain_material() -> ShaderMaterial:
	if terrain_mat_ref and is_instance_valid(terrain_mat_ref):
		return terrain_mat_ref
	var root := get_tree().current_scene
	if not root:
		return null
	# Без пробела в имени — иначе зима никогда не применялась к рельефу
	var terrain := root.find_child("SeamlessTerrain", true, false) as MeshInstance3D
	if terrain and terrain.material_override is ShaderMaterial:
		terrain_mat_ref = terrain.material_override as ShaderMaterial
		return terrain_mat_ref
	for n: Node in root.find_children("*", "Node3D", true, false):
		if n.has_method("_sample_surface_y"):
			var t := n.get_node_or_null("SeamlessTerrain") as MeshInstance3D
			if t and t.material_override is ShaderMaterial:
				terrain_mat_ref = t.material_override as ShaderMaterial
				return terrain_mat_ref
	return null

func _set_winter(winter: bool) -> void:
	is_winter = winter
	if (current_weather == Weather.RAINY or current_weather == Weather.THUNDERSTORM) and is_winter:
		current_weather = Weather.SNOWY
	elif current_weather == Weather.SNOWY and not is_winter:
		current_weather = Weather.RAINY
	var t_mat := _find_terrain_material()
	if t_mat:
		t_mat.set_shader_parameter("is_winter", winter)
		if winter:
			trail.clear()
			for i in range(250):
				trail.append(Vector3(9999.0, 0.0, 9999.0))
			t_mat.set_shader_parameter("trail", trail)
			snow_mat = t_mat
		else:
			snow_mat = null
	var root := get_tree().current_scene
	if root:
		var ground := root.find_child("MeshInstance3D", true, false) as MeshInstance3D
		if ground:
			ground.visible = false
		var grass := root.find_child("GrassField", true, false)
		if grass and grass is Node3D:
			(grass as Node3D).visible = false

func _process(delta: float) -> void:
	if auto_cycle_enabled:
		game_hour = fmod(game_hour + delta * day_speed_hours_per_sec, 24.0)
		weather_timer -= delta
		if weather_timer <= 0.0:
			_pick_next_realistic_weather()
	if current_weather == Weather.THUNDERSTORM:
		lightning_timer -= delta
		if lightning_timer <= 0.0:
			lightning_flash = randf_range(0.9, 1.4)
			lightning_timer = randf_range(3.5, 9.5)
	if lightning_flash > 0.0:
		lightning_flash = move_toward(lightning_flash, 0.0, delta * 5.5)
	if lightning_light:
		lightning_light.light_energy = lightning_flash * 8.0
		if player and lightning_flash > 0.01:
			lightning_light.global_position = player.global_position + Vector3(randf_range(-40, 40), 55, -65)
	_update_smooth_atmosphere(delta * 0.085)
	if karamken_label:
		var hh: int = int(game_hour)
		var mm: int = int((game_hour - float(hh)) * 60.0)
		karamken_label.text = "%s\n%s\nВремя в игре: %02d:%02d" % [weather_summary_text, moon_summary_text, hh, mm]
	if sky_shader_mat:
		var ws: float = lerpf(0.0015, 0.008, wind_factor)
		cloud_drift += Vector2(ws, ws * 0.45) * delta
		sky_shader_mat.set_shader_parameter("cloud_offset", cloud_drift)
	_update_moon_astronomy()
	if sun_visual and sun:
		var cam := get_viewport().get_camera_3d()
		sun_visual.global_position = (cam.global_position if cam else Vector3.ZERO) + sun.global_transform.basis.z.normalized() * 21000.0
		var cs = sun_mat.get_shader_parameter("sun_strength") if sun_mat else 0.0
		sun_visual.visible = (cs != null and float(cs) > 0.005)
	if stars_dome and stars_dome.visible:
		_update_sky_astronomy()
		var cam2 := get_viewport().get_camera_3d()
		if cam2:
			stars_dome.global_position = cam2.global_position
	if player and rain:
		rain.global_position = player.global_position + Vector3(0, 12.0, 0)
	if is_winter and player and snow_mat and player.global_position.distance_to(last_pos) >= 0.28:
		last_pos = player.global_position
		if trail.size() >= 250:
			trail.remove_at(0)
			trail.append(last_pos + Vector3(randf_range(-0.12, 0.12), 0, randf_range(-0.12, 0.12)))
			snow_mat.set_shader_parameter("trail", trail)

func _setup_particles(is_snow: bool) -> void:
	if not rain:
		return
	rain.amount = 1600 if is_snow else 1400
	rain.lifetime = 3.5 if is_snow else 1.2
	rain.visibility_aabb = AABB(Vector3(-25, -15, -25), Vector3(50, 30, 50))
	var pm := ParticleProcessMaterial.new()
	pm.emission_shape = ParticleProcessMaterial.EMISSION_SHAPE_BOX
	pm.emission_box_extents = Vector3(18.0, 1.0, 18.0)
	pm.direction = Vector3(0.35 if current_weather == Weather.THUNDERSTORM else 0.15, -1.0, 0.1)
	pm.spread = 25.0 if is_snow else 3.0
	pm.initial_velocity_min = 2.0 if is_snow else 14.0
	pm.initial_velocity_max = 4.0 if is_snow else 18.0
	rain.process_material = pm
	var dm := BoxMesh.new()
	dm.size = Vector3(0.06, 0.06, 0.06) if is_snow else Vector3(0.015, 0.45, 0.015)
	precip_mat = StandardMaterial3D.new()
	precip_mat.albedo_color = Color(0.95, 0.97, 1.0, 0.0) if is_snow else Color(0.75, 0.85, 0.95, 0.0)
	precip_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	precip_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	dm.material = precip_mat
	rain.draw_pass_1 = dm
