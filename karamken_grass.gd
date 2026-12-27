extends Node3D

@export var grass_texture_path: String = "res://grass.png"
@export var grass_size := Vector2(0.56, 0.27)
@export var cell_size: float = 52.0
@export var ring_radius_cells: int = 2
@export var blades_per_cell: int = 2600
@export var grass_view_distance: float = 105.0

var terrain_builder: Node3D
var terrain_mat: ShaderMaterial
var player_node: Node3D
var lakes_manager: Node3D
var grass_shader_mat: ShaderMaterial
var grass_shared_mesh: Mesh
var grass_chunk_pool: Array[MultiMeshInstance3D] = []
var active_grass_cells: Dictionary = {}
var pending_grass_cells: Array[Vector2i] = []
var in_flight_grass: Dictionary = {}
var last_grass_cell := Vector2i(99999, 99999)
var last_player_pos := Vector3(99999.0, 99999.0, 99999.0)
var grass_patch_noise: FastNoiseLite
var grass_clump_noise: FastNoiseLite
var last_winter_state: int = -1
var job_mutex := Mutex.new()
var completed_jobs: Array[Dictionary] = []
var shutting_down: bool = false
var map_size_m: float = 61440.0
var half_map_m: float = 30720.0
var t_offset := Vector3.ZERO


func _ready() -> void:
	await get_tree().process_frame
	await get_tree().process_frame
	var root := get_tree().current_scene
	if not root:
		return
	terrain_builder = _find_terrain_builder(root)
	player_node = _find_player(root)
	lakes_manager = _find_lakes_manager(root)
	if not terrain_builder:
		return
	var terrain := terrain_builder.get_node_or_null("SeamlessTerrain") as MeshInstance3D
	if terrain and terrain.material_override is ShaderMaterial:
		terrain_mat = terrain.material_override as ShaderMaterial
	t_offset = terrain_builder.get("terrain_offset") if "terrain_offset" in terrain_builder else Vector3.ZERO
	map_size_m = float(terrain_builder.get("map_size_meters")) if "map_size_meters" in terrain_builder else 61440.0
	half_map_m = map_size_m * 0.5
	_init_grass_streaming()


func _exit_tree() -> void:
	shutting_down = true


func _find_terrain_builder(root: Node) -> Node3D:
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("_sample_surface_y"):
			return n as Node3D
	return null


func _find_lakes_manager(root: Node) -> Node3D:
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("is_point_in_lake"):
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


func _process(_delta: float) -> void:
	if not terrain_builder or grass_chunk_pool.is_empty():
		return
	if not player_node or not is_instance_valid(player_node):
		var root := get_tree().current_scene
		if root:
			player_node = _find_player(root)
	if not lakes_manager or not is_instance_valid(lakes_manager):
		var root2 := get_tree().current_scene
		if root2:
			lakes_manager = _find_lakes_manager(root2)
	_flush_completed_jobs(1)

	var winter_on := false
	if terrain_mat:
		var w_param = terrain_mat.get_shader_parameter("is_winter")
		winter_on = bool(w_param) if w_param != null else false
	var w_int := 1 if winter_on else 0
	if w_int != last_winter_state:
		last_winter_state = w_int
		visible = not winter_on
	if winter_on:
		return

	var p_pos := player_node.global_position if player_node else Vector3.ZERO
	if grass_shader_mat and p_pos.distance_squared_to(last_player_pos) > 0.0009:
		last_player_pos = p_pos
		grass_shader_mat.set_shader_parameter("player_pos", p_pos)

	var g_cell := Vector2i(int(floorf(p_pos.x / cell_size)), int(floorf(p_pos.z / cell_size)))
	if g_cell != last_grass_cell:
		last_grass_cell = g_cell
		_schedule_grass_ring(g_cell)
	if not pending_grass_cells.is_empty() and in_flight_grass.size() < 2:
		_dispatch_grass_cell(pending_grass_cells.pop_front())


func _init_grass_streaming() -> void:
	for ch in get_children():
		remove_child(ch)
		ch.queue_free()
	grass_chunk_pool.clear()
	active_grass_cells.clear()
	pending_grass_cells.clear()
	in_flight_grass.clear()
	last_grass_cell = Vector2i(99999, 99999)
	job_mutex.lock()
	completed_jobs.clear()
	job_mutex.unlock()

	var grass_tex: Texture2D = null
	if ResourceLoader.exists(grass_texture_path):
		grass_tex = load(grass_texture_path)
	if not grass_tex:
		push_warning("KaramkenGrass: не найден " + grass_texture_path)
		return

	grass_patch_noise = FastNoiseLite.new()
	grass_patch_noise.seed = 41892
	grass_patch_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	grass_patch_noise.fractal_type = FastNoiseLite.FRACTAL_FBM
	grass_patch_noise.fractal_octaves = 3
	grass_patch_noise.frequency = 0.024

	grass_clump_noise = FastNoiseLite.new()
	grass_clump_noise.seed = 91307
	grass_clump_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	grass_clump_noise.fractal_type = FastNoiseLite.FRACTAL_FBM
	grass_clump_noise.fractal_octaves = 2
	grass_clump_noise.frequency = 0.14

	# Две скрещённые плоскости + индексация: 8 вершин на травинку вместо 18.
	# Имена tl_v / tr_v — просто tl и tr конфликтуют с методами базового класса.
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	var angles := [0.0, deg_to_rad(90.0)]
	var hw: float = grass_size.x * 0.5
	var h: float = grass_size.y
	for angle: float in angles:
		var dir := Vector3(cos(angle), 0.0, sin(angle))
		var bl_v := -dir * hw
		var br_v := dir * hw
		var tl_v := -dir * hw + Vector3(0.0, h, 0.0)
		var tr_v := dir * hw + Vector3(0.0, h, 0.0)
		st.set_uv(Vector2(0.0, 1.0)); st.add_vertex(bl_v)
		st.set_uv(Vector2(1.0, 1.0)); st.add_vertex(br_v)
		st.set_uv(Vector2(1.0, 0.0)); st.add_vertex(tr_v)
		st.set_uv(Vector2(0.0, 1.0)); st.add_vertex(bl_v)
		st.set_uv(Vector2(1.0, 0.0)); st.add_vertex(tr_v)
		st.set_uv(Vector2(0.0, 0.0)); st.add_vertex(tl_v)
	st.generate_normals()
	st.index()
	grass_shared_mesh = st.commit()

	var fade_start: float = grass_view_distance * 0.65
	var fade_end: float = grass_view_distance * 0.94
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode cull_disabled, diffuse_burley, specular_disabled;

uniform sampler2D tex_albedo : source_color, filter_linear_mipmap;
uniform vec3 player_pos = vec3(9999.0);
uniform float fade_start = 68.0;
uniform float fade_end = 99.0;

varying float v_dist_fade;
varying float v_patch_shade;
varying float v_dry_mix;

void vertex() {
	vec3 world_pos = MODEL_MATRIX[3].xyz;
	float h_ratio = clamp(1.0 - UV.y, 0.0, 1.0);
	float tip_mask = h_ratio * h_ratio;
	float cam_dist = length(world_pos.xz - player_pos.xz);
	v_dist_fade = 1.0 - smoothstep(fade_start, fade_end, cam_dist);
	float w_shade = sin(world_pos.x * 0.37 + world_pos.z * 0.29) * 0.5 + 0.5;
	float w_shade2 = sin(-world_pos.x * 0.21 + world_pos.z * 0.43 + 1.7) * 0.5 + 0.5;
	v_patch_shade = 0.74 + 0.26 * (w_shade * 0.6 + w_shade2 * 0.4);
	v_dry_mix = smoothstep(0.22, 0.78, w_shade2 * 0.65 + (1.0 - w_shade) * 0.35);
	VERTEX.y *= v_dist_fade;
	if (cam_dist < 24.0) {
		float wave = sin(TIME * 1.6 + world_pos.x * 0.8 + world_pos.z * 0.8) * 0.025;
		VERTEX.x += wave * tip_mask;
		VERTEX.z += wave * 0.5 * tip_mask;
		vec2 diff = world_pos.xz - player_pos.xz;
		float radius = 0.65;
		if (cam_dist < radius && h_ratio > 0.05) {
			float push = smoothstep(radius, 0.15, cam_dist) * tip_mask;
			vec2 push_dir = cam_dist > 0.001 ? normalize(diff) : vec2(1.0, 0.0);
			vec2 world_offset = push_dir * push * 0.14;
			VERTEX.x += dot(world_offset, normalize(MODEL_MATRIX[0].xz));
			VERTEX.z += dot(world_offset, normalize(MODEL_MATRIX[2].xz));
			VERTEX.y *= (1.0 - push * 0.32);
		}
	}
}

void fragment() {
	if (v_dist_fade <= 0.02) discard;
	vec4 col = texture(tex_albedo, UV);
	float g_luma = dot(col.rgb, vec3(0.299, 0.587, 0.114));
	vec3 base_gray = mix(vec3(g_luma), col.rgb, 0.36);
	vec3 olive_tone = vec3(0.50, 0.56, 0.34);
	vec3 dry_tone = vec3(0.58, 0.46, 0.28);
	vec3 subarctic_grass = base_gray * mix(olive_tone, dry_tone, v_dry_mix) * v_patch_shade;
	ALBEDO = clamp(subarctic_grass, vec3(0.02), vec3(0.42));
	ALPHA = col.a * v_dist_fade;
	ALPHA_SCISSOR_THRESHOLD = mix(0.44, 0.26, 1.0 - v_dist_fade);
	NORMAL = vec3(0.0, 1.0, 0.0);
	ROUGHNESS = 1.0;
	SPECULAR = 0.0;
}
"""
	grass_shader_mat = ShaderMaterial.new()
	grass_shader_mat.shader = sh
	grass_shader_mat.set_shader_parameter("tex_albedo", grass_tex)
	grass_shader_mat.set_shader_parameter("fade_start", fade_start)
	grass_shader_mat.set_shader_parameter("fade_end", fade_end)
	grass_shared_mesh.surface_set_material(0, grass_shader_mat)

	var grid_dim: int = ring_radius_cells * 2 + 1
	var total_cells: int = grid_dim * grid_dim
	for idx in range(total_cells):
		var mm := MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.mesh = grass_shared_mesh
		mm.instance_count = blades_per_cell
		var mmi := MultiMeshInstance3D.new()
		mmi.name = "DenseGrassCell_%d" % idx
		mmi.multimesh = mm
		mmi.visibility_range_end = grass_view_distance
		mmi.visibility_range_end_margin = 16.0
		mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		mmi.visible = false
		add_child(mmi)
		grass_chunk_pool.append(mmi)

	print("=== ТРАВА: ячеек %d | травинок на ячейку %d | дальность %.0f м ===" % [
		total_cells, blades_per_cell, grass_view_distance])

	var start_pos := player_node.global_position if player_node else Vector3.ZERO
	last_grass_cell = Vector2i(int(floorf(start_pos.x / cell_size)), int(floorf(start_pos.z / cell_size)))
	_schedule_grass_ring(last_grass_cell)
	for _init_step in range(9):
		if pending_grass_cells.is_empty():
			break
		_dispatch_grass_cell(pending_grass_cells.pop_front())


func _schedule_grass_ring(center_cell: Vector2i) -> void:
	var needed: Dictionary = {}
	for dx in range(-ring_radius_cells, ring_radius_cells + 1):
		for dz in range(-ring_radius_cells, ring_radius_cells + 1):
			needed[Vector2i(center_cell.x + dx, center_cell.y + dz)] = true
	for mmi in grass_chunk_pool:
		if mmi.visible:
			var cell_key: Vector2i = mmi.get_meta("cell_key", Vector2i(99999, 99999))
			if not needed.has(cell_key):
				mmi.visible = false
				active_grass_cells.erase(cell_key)
	var new_list: Array[Vector2i] = []
	for cell_key: Vector2i in needed.keys():
		if not active_grass_cells.has(cell_key) and not in_flight_grass.has(cell_key):
			new_list.append(cell_key)
	new_list.sort_custom(func(a: Vector2i, b: Vector2i) -> bool:
		return a.distance_squared_to(center_cell) < b.distance_squared_to(center_cell))
	pending_grass_cells = new_list


func _dispatch_grass_cell(cell_key: Vector2i) -> void:
	if active_grass_cells.has(cell_key) or in_flight_grass.has(cell_key):
		return
	in_flight_grass[cell_key] = true
	WorkerThreadPool.add_task(func() -> void:
		_worker_build_grass_cell(cell_key))


func _worker_build_grass_cell(cell_key: Vector2i) -> void:
	if shutting_down:
		return
	var x0: float = float(cell_key.x) * cell_size
	var z0: float = float(cell_key.y) * cell_size
	var count: int = blades_per_cell
	var buf := PackedFloat32Array()
	buf.resize(count * 12)
	var rng := RandomNumberGenerator.new()
	rng.seed = (int(cell_key.x) * 73856093) ^ (int(cell_key.y) * 19349663)
	var placed: int = 0
	var min_y: float = 99999.0
	var max_y: float = -99999.0
	var safe_lim: float = half_map_m * 0.79

	for j in range(count):
		var off: int = j * 12
		var wx: float = x0 + rng.randf_range(0.0, cell_size)
		var wz: float = z0 + rng.randf_range(0.0, cell_size)
		var lx: float = wx - t_offset.x
		var lz: float = wz - t_offset.z
		var valid: bool = (maxf(absf(lx), absf(lz)) <= safe_lim)
		if valid and lakes_manager and bool(lakes_manager.call("is_point_in_lake", wx, wz, 2.0)):
			valid = false
		var h0: float = 0.0
		var slope_vec := Vector3.UP
		if valid:
			h0 = float(terrain_builder.call("_sample_surface_y", lx, lz)) + t_offset.y
			if h0 <= -500.0 or h0 > 225.0:
				valid = false
			else:
				var hx: float = float(terrain_builder.call("_sample_surface_y", lx + 8.0, lz)) + t_offset.y
				var hz: float = float(terrain_builder.call("_sample_surface_y", lx, lz + 8.0)) + t_offset.y
				slope_vec = Vector3(h0 - hx, 8.0, h0 - hz).normalized()
				var slope: float = 1.0 - clampf(slope_vec.y, 0.0, 1.0)
				if slope > 0.28:
					valid = false
				else:
					var macro_patch: float = smoothstep(-0.28, 0.34, grass_patch_noise.get_noise_2d(wx, wz))
					var micro_tuft: float = smoothstep(-0.22, 0.42, grass_clump_noise.get_noise_2d(wx, wz))
					var slope_prob: float = 1.0 - smoothstep(0.08, 0.28, slope + grass_patch_noise.get_noise_2d(wx * 0.8, wz * 0.8) * 0.06)
					if rng.randf() > slope_prob * macro_patch * (0.30 + 0.70 * micro_tuft):
						valid = false
		if not valid:
			for k in range(11):
				buf[off + k] = 0.0
			buf[off + 7] = -5000.0
			continue
		var b := Basis().rotated(Vector3.UP, rng.randf_range(0.0, TAU))
		b = b.slerp(Basis(Quaternion(Vector3.UP, slope_vec)) * b, 0.65)
		var s: float = rng.randf_range(0.72, 1.38)
		b = b.scaled(Vector3(s, s * rng.randf_range(0.78, 1.12), s))
		min_y = minf(min_y, h0 - 0.2)
		max_y = maxf(max_y, h0 + 0.8)
		# Трансформы локальные: узел стоит в центре ячейки
		buf[off + 0] = b.x.x; buf[off + 1] = b.y.x; buf[off + 2] = b.z.x; buf[off + 3] = wx - x0
		buf[off + 4] = b.x.y; buf[off + 5] = b.y.y; buf[off + 6] = b.z.y; buf[off + 7] = h0
		buf[off + 8] = b.x.z; buf[off + 9] = b.y.z; buf[off + 10] = b.z.z; buf[off + 11] = wz - z0
		placed += 1

	job_mutex.lock()
	completed_jobs.append({
		"cell": cell_key,
		"origin": Vector3(x0, 0.0, z0),
		"buf": buf,
		"placed": placed,
		"aabb": AABB(Vector3(-2.0, min_y, -2.0), Vector3(cell_size + 4.0, maxf(2.0, max_y - min_y), cell_size + 4.0))
	})
	job_mutex.unlock()


func _flush_completed_jobs(max_per_frame: int) -> void:
	for _i in range(max_per_frame):
		job_mutex.lock()
		if completed_jobs.is_empty():
			job_mutex.unlock()
			return
		var job: Dictionary = completed_jobs.pop_front()
		job_mutex.unlock()
		var cell_key: Vector2i = job["cell"]
		in_flight_grass.erase(cell_key)
		if absi(cell_key.x - last_grass_cell.x) > ring_radius_cells or absi(cell_key.y - last_grass_cell.y) > ring_radius_cells or active_grass_cells.has(cell_key):
			continue
		var found: int = -1
		for i in range(grass_chunk_pool.size()):
			if not grass_chunk_pool[i].visible:
				found = i
				break
		if found == -1:
			continue
		var mmi := grass_chunk_pool[found]
		var buf: PackedFloat32Array = job["buf"]
		# Защита: если плотность сменилась, пока поток считал — буфер не того размера
		if buf.size() != mmi.multimesh.instance_count * 12:
			continue
		mmi.position = job["origin"]
		mmi.multimesh.buffer = buf
		mmi.set_meta("cell_key", cell_key)
		if int(job["placed"]) > 0:
			mmi.custom_aabb = job["aabb"]
			mmi.visible = true
		else:
			mmi.visible = false
		active_grass_cells[cell_key] = found
