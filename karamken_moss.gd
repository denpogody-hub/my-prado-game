extends Node3D

@export var moss_atlas_path: String = "res://terrain_data/moss_opaque_1024_1.png"
@export var patch_size: float = 52.0
@export var patch_subdiv: int = 48
@export var shell_layers: int = 3
@export var max_thickness: float = 0.048
@export var detail_distance: float = 22.0

var terrain_builder: Node3D
var terrain_mat: ShaderMaterial
var player_node: Node3D
var shell_mmi: MultiMeshInstance3D
var shell_mat: ShaderMaterial
var detail_tex: ImageTexture
var last_player_pos := Vector3(99999.0, 99999.0, 99999.0)
var last_winter_state: int = -1


func _ready() -> void:
	await get_tree().process_frame
	await get_tree().process_frame
	var root := get_tree().current_scene
	if not root:
		return
	player_node = _find_player(root)
	# Ждём, пока рельеф реально запечётся — иначе мох не строится
	for _i in range(900):
		terrain_builder = _find_terrain_builder(root)
		if terrain_builder and "baked_heights" in terrain_builder:
			var bh: PackedFloat32Array = terrain_builder.get("baked_heights")
			if not bh.is_empty():
				break
		await get_tree().process_frame
	if not terrain_builder:
		return
	var terrain := terrain_builder.get_node_or_null("SeamlessTerrain") as MeshInstance3D
	if terrain and terrain.material_override is ShaderMaterial:
		terrain_mat = terrain.material_override as ShaderMaterial
	_build_shell_carpet()


func _find_terrain_builder(root: Node) -> Node3D:
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("_sample_surface_y"):
			return n as Node3D
	return null


func _find_player(root: Node) -> Node3D:
	for candidate: String in ["player", "Player"]:
		var n := root.get_node_or_null(candidate)
		if n and n is Node3D:
			return n as Node3D
	for ch in root.find_children("*", "CharacterBody3D", true, false):
		if ch is Node3D:
			return ch as Node3D
	return null


# Бесшовное поле из суммы синусов с целыми частотами. Один раз при загрузке.
func _bake_detail_texture() -> void:
	var size: int = 128
	var terms := [
		[1, 0, 1.0], [0, 1, 1.0], [2, 1, 0.72],
		[1, 2, 0.72], [3, 2, 0.46], [2, 3, 0.46],
		[5, 3, 0.24], [3, 5, 0.24]
	]
	var fields: Array = []
	for c in range(4):
		var rng := RandomNumberGenerator.new()
		rng.seed = 51230 + c * 977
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
			img.set_pixel(x, z, Color(fields[0][i], fields[1][i], fields[2][i], fields[3][i]))
	detail_tex = ImageTexture.create_from_image(img)
	print("=== МОХ: детализация запечена, слоёв %d, сетка %d ===" % [shell_layers, patch_subdiv])


func _process(_delta: float) -> void:
	if not shell_mmi or not shell_mat or not terrain_builder:
		return
	if not player_node or not is_instance_valid(player_node):
		var root := get_tree().current_scene
		if root:
			player_node = _find_player(root)
	var winter_on := false
	if terrain_mat:
		var w_param = terrain_mat.get_shader_parameter("is_winter")
		winter_on = bool(w_param) if w_param != null else false
	var w_int := 1 if winter_on else 0
	if w_int != last_winter_state:
		last_winter_state = w_int
		shell_mmi.visible = not winter_on
	if winter_on or not player_node:
		return
	var p_pos := player_node.global_position
	if p_pos.distance_squared_to(last_player_pos) > 0.0009:
		last_player_pos = p_pos
		var snap: float = 0.25
		shell_mmi.global_position = Vector3(roundf(p_pos.x / snap) * snap, 0.0, roundf(p_pos.z / snap) * snap)


func _build_shell_carpet() -> void:
	for ch in get_children():
		remove_child(ch)
		ch.queue_free()
	shell_mmi = null
	shell_mat = null
	if not ResourceLoader.exists(moss_atlas_path):
		push_warning("KaramkenMoss: не найден атлас " + moss_atlas_path)
		return
	if not terrain_builder or not "baked_heights" in terrain_builder:
		return
	var moss_tex: Texture2D = load(moss_atlas_path)
	var baked_heights: PackedFloat32Array = terrain_builder.get("baked_heights")
	var grid_w: int = int(terrain_builder.get("baked_grid_w"))
	var map_size: float = float(terrain_builder.get("map_size_meters"))
	var t_offset: Vector3 = terrain_builder.get("terrain_offset")
	if not moss_tex or baked_heights.is_empty() or grid_w < 2:
		return
	if not detail_tex:
		_bake_detail_texture()

	var h_img := Image.create_from_data(grid_w, grid_w, false, Image.FORMAT_RF, baked_heights.to_byte_array())
	var h_tex := ImageTexture.create_from_image(h_img)
	var pm := PlaneMesh.new()
	pm.size = Vector2(patch_size, patch_size)
	pm.subdivide_width = patch_subdiv
	pm.subdivide_depth = patch_subdiv

	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode blend_mix, depth_draw_never, cull_back, diffuse_burley, specular_disabled;

uniform sampler2D height_tex : filter_nearest, repeat_disable;
uniform sampler2D moss_atlas : source_color, filter_linear_mipmap, repeat_disable;
uniform sampler2D detail_tex : filter_linear_mipmap, repeat_enable;
uniform vec3 terrain_offset;
uniform float map_size = 61440.0;
uniform float grid_res = 768.0;
uniform float half_patch = 26.0;
uniform float max_thick = 0.048;
uniform float detail_dist = 22.0;

varying float v_layer;
varying float v_edge;
varying float v_slope;
varying float v_world_y;
varying vec2 v_wp_xz;
varying float v_detail;

float get_exact_y(vec2 world_xz) {
	vec2 local_xz = world_xz - terrain_offset.xz;
	vec2 uv = clamp((local_xz + vec2(map_size * 0.5)) / map_size, vec2(0.0), vec2(1.0));
	vec2 gp = uv * grid_res;
	vec2 cell = floor(gp);
	vec2 f = fract(gp);
	float dim = grid_res + 1.0;
	float h00 = texture(height_tex, (cell + vec2(0.5, 0.5)) / dim).r;
	float h10 = texture(height_tex, (cell + vec2(1.5, 0.5)) / dim).r;
	float h01 = texture(height_tex, (cell + vec2(0.5, 1.5)) / dim).r;
	float h11 = texture(height_tex, (cell + vec2(1.5, 1.5)) / dim).r;
	float h = (f.x + f.y <= 1.0)
		? (h00 + f.x * (h10 - h00) + f.y * (h01 - h00))
		: (h11 + (1.0 - f.x) * (h01 - h11) + (1.0 - f.y) * (h10 - h11));
	return h + terrain_offset.y;
}

vec3 cell_sample(vec2 cell_xy, vec2 q) {
	vec2 local = (fract(q * 1.45) - 0.5) * 0.22 + 0.5;
	return texture(moss_atlas, (cell_xy + local) * 0.5).rgb;
}

void vertex() {
	v_layer = INSTANCE_CUSTOM.x;
	vec3 wp = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	v_wp_xz = wp.xz;
	v_edge = 1.0 - smoothstep(0.30, 0.94, length(VERTEX.xz) / half_patch);
	float base_y = get_exact_y(wp.xz);
	v_world_y = base_y;
	float e = 14.0;
	float hx = get_exact_y(wp.xz + vec2(e, 0.0));
	float hz = get_exact_y(wp.xz + vec2(0.0, e));
	vec3 nrm = normalize(vec3(base_y - hx, e, base_y - hz));
	v_slope = 1.0 - clamp(nrm.y, 0.0, 1.0);
	NORMAL = nrm;
	float cam_d = length(wp.xz - CAMERA_POSITION_WORLD.xz);
	v_detail = 1.0 - smoothstep(detail_dist * 0.45, detail_dist, cam_d);
	float hummock = texture(detail_tex, wp.xz / 9.0).r * 0.024;
	VERTEX.y = base_y + 0.032 + hummock + v_layer * max_thick * v_detail * v_edge;
}

void fragment() {
	if (v_detail <= 0.01) discard;
	vec4 mac = texture(detail_tex, v_wp_xz / 112.0);
	vec4 mic = texture(detail_tex, v_wp_xz / 9.0);
	float edge_n = mac.g;
	float slope_mask = 1.0 - smoothstep(0.06, 0.26, v_slope + (edge_n - 0.5) * 0.24);
	float elev_mask = 1.0 - smoothstep(195.0, 245.0, v_world_y + (edge_n - 0.5) * 28.0);
	float patch_fade = smoothstep(0.36, 0.68, edge_n);
	float cover = v_edge * slope_mask * elev_mask * v_detail * patch_fade;
	if (cover < 0.004) discard;

	vec2 stalk_grid = v_wp_xz * 22.0;
	vec2 sid = floor(stalk_grid);
	vec2 sf = fract(stalk_grid) - 0.5;
	float rnd_h = fract(sin(dot(sid, vec2(127.1, 311.7))) * 43758.5453);
	float stalk_r = length(sf) * 1.95;
	float strand = (1.0 - smoothstep(0.75 - v_layer * 0.42, 1.12 - v_layer * 0.42, stalk_r))
		* smoothstep(v_layer - 0.18, v_layer + 0.12, rnd_h * 0.92 + 0.12);
	float a = cover * (v_layer < 0.01 ? 0.68 : strand);
	if (a < 0.005) discard;

	vec2 q = v_wp_xz + (mac.ba - 0.5) * 3.2;
	vec3 c_moss = cell_sample(vec2(1.0, 0.0), q + vec2(7.3, 2.9));
	vec3 c_sphag = cell_sample(vec2(0.0, 1.0), q + vec2(13.1, 17.7));
	vec3 c_mix = cell_sample(vec2(1.0, 1.0), q + vec2(3.7, 11.3));
	vec3 c_yagel = cell_sample(vec2(0.0, 0.0), q);
	float z_dry = smoothstep(0.34, 0.68, mic.b);
	float z_warm = smoothstep(0.32, 0.68, mac.a);
	vec3 col = mix(mix(c_moss, c_sphag, z_warm), mix(c_mix, c_yagel, 0.55), z_dry);
	float col_luma = dot(col, vec3(0.299, 0.587, 0.114));
	col = mix(vec3(col_luma), col, 0.72) * 0.76;

	ALBEDO = col * mix(0.84, 1.02, v_layer);
	ALPHA = clamp(a, 0.0, 1.0);
	NORMAL_MAP = normalize(vec3(sf.x * 1.15 * v_detail, sf.y * 1.15 * v_detail, 1.0)) * 0.5 + 0.5;
	NORMAL_MAP_DEPTH = 0.45 * v_detail;
	ROUGHNESS = 0.96;
	SPECULAR = 0.0;
}
"""
	shell_mat = ShaderMaterial.new()
	shell_mat.shader = sh
	shell_mat.set_shader_parameter("height_tex", h_tex)
	shell_mat.set_shader_parameter("moss_atlas", moss_tex)
	shell_mat.set_shader_parameter("detail_tex", detail_tex)
	shell_mat.set_shader_parameter("terrain_offset", t_offset)
	shell_mat.set_shader_parameter("map_size", map_size)
	shell_mat.set_shader_parameter("grid_res", float(grid_w - 1))
	shell_mat.set_shader_parameter("half_patch", patch_size * 0.5)
	shell_mat.set_shader_parameter("max_thick", max_thickness)
	shell_mat.set_shader_parameter("detail_dist", detail_distance)

	var layers: int = maxi(1, shell_layers)
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_custom_data = true
	mm.mesh = pm
	mm.instance_count = layers
	for i in range(layers):
		mm.set_instance_transform(i, Transform3D.IDENTITY)
		var t_layer: float = float(i) / maxf(1.0, float(layers - 1))
		mm.set_instance_custom_data(i, Color(t_layer, 0.0, 0.0, 1.0))

	shell_mmi = MultiMeshInstance3D.new()
	shell_mmi.name = "MossShellCarpet"
	shell_mmi.multimesh = mm
	shell_mmi.material_override = shell_mat
	shell_mmi.custom_aabb = AABB(Vector3(-200.0, -1000.0, -200.0), Vector3(400.0, 2000.0, 400.0))
	shell_mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(shell_mmi)
