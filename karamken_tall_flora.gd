extends Node3D

@export var flora_glb_path: String = "res://models/karamken_grass_pack.glb"
@export var cell_size: float = 44.0
@export var ring_radius_cells: int = 2
@export var clumps_per_cell_per_variant: int = 180
@export var grass_height_scale: float = 0.48
@export var grass_width_scale: float = 1.35

var terrain_builder: Node3D
var terrain_mat: ShaderMaterial
var player_node: Node3D
var lakes_manager: Node3D
var korona_node: Node3D

var variant_meshes: Array[Mesh] = Array([], TYPE_OBJECT, "Mesh", null)
var variant_is_sedge: Array[bool] = []
var shared_shaders: Dictionary = {}
var flora_shaders: Array[ShaderMaterial] = Array([], TYPE_OBJECT, "ShaderMaterial", null)

var chunk_pools: Array[Array] = []
var active_cells: Dictionary = {}
var pending_cells: Array[Vector2i] = []
var in_flight_cells: Dictionary = {}
var last_center_cell := Vector2i(99999, 99999)
var last_actor_pos := Vector3(99999.0, 99999.0, 99999.0)
var last_winter_state: int = -1

var patch_noise: FastNoiseLite
var clump_noise: FastNoiseLite
var wet_noise: FastNoiseLite
var job_mutex := Mutex.new()
var completed_jobs: Array[Dictionary] = []
var shutting_down: bool = false

var map_size_m: float = 20480.0
var half_map_m: float = 10240.0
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
	korona_node = root.find_child("KoronaPeakLandmark", true, false) as Node3D
	if not terrain_builder:
		return

	var terrain := terrain_builder.get_node_or_null("SeamlessTerrain") as MeshInstance3D
	if terrain and terrain.material_override is ShaderMaterial:
		terrain_mat = terrain.material_override as ShaderMaterial

	t_offset = terrain_builder.get("terrain_offset") if "terrain_offset" in terrain_builder else Vector3.ZERO
	map_size_m = float(terrain_builder.get("map_size_meters")) if "map_size_meters" in terrain_builder else 20480.0
	half_map_m = map_size_m * 0.5

	if _load_flora_pack():
		_init_streaming()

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
	for candidate in ["player", "Player"]:
		var n := root.get_node_or_null(candidate)
		if n and n is Node3D:
			return n as Node3D
	for ch in root.find_children("*", "CharacterBody3D", true, false):
		if ch is Node3D:
			return ch as Node3D
	return null

func _load_flora_pack() -> bool:
	if not ResourceLoader.exists(flora_glb_path):
		push_warning("KaramkenTallFlora: файл не найден -> " + flora_glb_path)
		return false
	var packed: PackedScene = load(flora_glb_path)
	if not packed:
		return false

	var temp_root := packed.instantiate()
	var items: Array[MeshInstance3D] = []
	for node in temp_root.find_children("*", "MeshInstance3D", true, false):
		var mi := node as MeshInstance3D
		if mi and mi.mesh:
			items.append(mi)
	items.sort_custom(func(a: MeshInstance3D, b: MeshInstance3D) -> bool:
		return a.name < b.name
	)

	for mi in items:
		var m := mi.mesh.duplicate() as Mesh
		var orig_mat := mi.get_active_material(0)
		var smat := _get_or_create_flora_shader(orig_mat)
		for s in range(m.get_surface_count()):
			m.surface_set_material(s, smat)
		variant_meshes.append(m)
		variant_is_sedge.append("Sedge" in mi.name)

	temp_root.queue_free()
	return not variant_meshes.is_empty()
func _get_or_create_flora_shader(orig: Material) -> ShaderMaterial:
	var alb: Texture2D = null
	if orig is BaseMaterial3D:
		alb = (orig as BaseMaterial3D).albedo_texture
	var key := alb.resource_path if (alb and alb.resource_path != "") else str(alb.get_instance_id() if alb else 0)
	if shared_shaders.has(key):
		return shared_shaders[key]

	var sh := Shader.new()
	sh.code = """
	shader_type spatial;
	render_mode cull_disabled, diffuse_lambert, specular_disabled;
	uniform sampler2D tex_albedo : source_color, filter_nearest, repeat_disable;
	uniform bool has_tex = false;
	uniform vec3 actor_pos = vec3(9999.0);
	varying float v_dist_fade;
	varying float v_shade;

	void vertex() {
		vec3 world_pos = MODEL_MATRIX[3].xyz;
		float cam_dist = length(world_pos.xz - actor_pos.xz);

		// Разброс дальности появления +-16м для каждого куста, чтобы не было видимой линии границы
		float jitter = fract(sin(dot(floor(world_pos.xz * 1.3), vec2(12.9898, 78.233))) * 43758.5453) * 18.0 - 9.0;
		v_dist_fade = 1.0 - smoothstep(74.0 + jitter, 102.0 + jitter, cam_dist);

		float h_ratio = clamp(VERTEX.y * 2.2, 0.0, 1.2);
		float tip_mask = h_ratio * h_ratio;
		float n_s = sin(world_pos.x * 0.25 + world_pos.z * 0.21) * 0.5 + 0.5;
		v_shade = 0.78 + 0.24 * n_s;

		if (cam_dist < 26.0) {
			float wave = sin(TIME * 1.85 + world_pos.x * 0.48 + world_pos.z * 0.42) * 0.030;
			VERTEX.x += wave * tip_mask;
			VERTEX.z += wave * 0.6 * tip_mask;

			vec2 diff = world_pos.xz - actor_pos.xz;
			if (cam_dist < 0.62 && h_ratio > 0.08) {
				float push = smoothstep(0.62, 0.14, cam_dist) * tip_mask;
				vec2 push_dir = cam_dist > 0.001 ? normalize(diff) : vec2(1.0, 0.0);
				vec2 w_off = push_dir * push * 0.11;
				VERTEX.x += dot(w_off, normalize(MODEL_MATRIX[0].xz));
				VERTEX.z += dot(w_off, normalize(MODEL_MATRIX[2].xz));
				VERTEX.y *= (1.0 - push * 0.16);
			}
		}
	}

	void fragment() {
		vec4 col = has_tex ? texture(tex_albedo, UV) : vec4(0.24, 0.34, 0.18, 1.0);
		ALBEDO = col.rgb * v_shade;
		ALPHA = col.a * v_dist_fade;
		ALPHA_SCISSOR_THRESHOLD = 0.44;
		NORMAL = vec3(0.0, 1.0, 0.0);
		ROUGHNESS = 0.96;
		SPECULAR = 0.0;
	}
	"""
	var smat := ShaderMaterial.new()
	smat.shader = sh
	smat.set_shader_parameter("has_tex", alb != null)
	if alb:
		smat.set_shader_parameter("tex_albedo", alb)
	shared_shaders[key] = smat
	flora_shaders.append(smat)
	return smat

func _init_streaming() -> void:
	for ch in get_children():
		remove_child(ch)
		ch.queue_free()

	chunk_pools.clear()
	active_cells.clear()
	pending_cells.clear()
	in_flight_cells.clear()
	last_center_cell = Vector2i(99999, 99999)

	patch_noise = FastNoiseLite.new()
	patch_noise.seed = 67213
	patch_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	patch_noise.fractal_type = FastNoiseLite.FRACTAL_FBM
	patch_noise.fractal_octaves = 2
	patch_noise.frequency = 0.016

	clump_noise = FastNoiseLite.new()
	clump_noise.seed = 84129
	clump_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	clump_noise.frequency = 0.085

	wet_noise = FastNoiseLite.new()
	wet_noise.seed = 19457
	wet_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	wet_noise.frequency = 0.014

	var grid_dim: int = ring_radius_cells * 2 + 1
	var total_cells: int = grid_dim * grid_dim
	var v_cnt := variant_meshes.size()

	for v_idx in range(v_cnt):
		var pool_for_variant: Array[MultiMeshInstance3D] = []
		for c_idx in range(total_cells):
			var mm := MultiMesh.new()
			mm.transform_format = MultiMesh.TRANSFORM_3D
			mm.mesh = variant_meshes[v_idx]
			mm.instance_count = clumps_per_cell_per_variant
			var mmi := MultiMeshInstance3D.new()
			mmi.name = "TallFlora_%d_Cell_%d" % [v_idx, c_idx]
			mmi.multimesh = mm
			mmi.visibility_range_end = 118.0
			mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			mmi.visible = false
			add_child(mmi)
			pool_for_variant.append(mmi)
		chunk_pools.append(pool_for_variant)

	var start_pos := player_node.global_position if player_node else Vector3.ZERO
	last_center_cell = Vector2i(int(floorf(start_pos.x / cell_size)), int(floorf(start_pos.z / cell_size)))
	_schedule_ring(last_center_cell)
	for _s in range(6):
		if pending_cells.is_empty():
			break
		_dispatch_cell(pending_cells.pop_front())

func _process(_delta: float) -> void:
	if not terrain_builder or chunk_pools.is_empty():
		return
	if not player_node or not is_instance_valid(player_node):
		var root := get_tree().current_scene
		if root:
			player_node = _find_player(root)
	if not korona_node or not is_instance_valid(korona_node):
		var root := get_tree().current_scene
		if root:
			korona_node = root.find_child("KoronaPeakLandmark", true, false) as Node3D

	_flush_completed_jobs(2)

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
	if p_pos.distance_squared_to(last_actor_pos) > 0.0025:
		last_actor_pos = p_pos
		for smat in flora_shaders:
			if smat:
				smat.set_shader_parameter("actor_pos", p_pos)

	var cur_cell := Vector2i(int(floorf(p_pos.x / cell_size)), int(floorf(p_pos.z / cell_size)))
	if cur_cell != last_center_cell:
		last_center_cell = cur_cell
		_schedule_ring(cur_cell)

	if not pending_cells.is_empty() and in_flight_cells.size() < 2:
		_dispatch_cell(pending_cells.pop_front())
func _schedule_ring(center_cell: Vector2i) -> void:
	var needed: Dictionary = {}
	for dx in range(-ring_radius_cells, ring_radius_cells + 1):
		for dz in range(-ring_radius_cells, ring_radius_cells + 1):
			needed[Vector2i(center_cell.x + dx, center_cell.y + dz)] = true

	var v_cnt := chunk_pools.size()
	var pool_len := chunk_pools[0].size() if v_cnt > 0 else 0
	for slot_idx in range(pool_len):
		var first_mmi: MultiMeshInstance3D = chunk_pools[0][slot_idx]
		if first_mmi.has_meta("cell_key"):
			var ck: Vector2i = first_mmi.get_meta("cell_key")
			if not needed.has(ck):
				for v_idx in range(v_cnt):
					var mmi_slot: MultiMeshInstance3D = chunk_pools[v_idx][slot_idx]
					mmi_slot.visible = false
					mmi_slot.remove_meta("cell_key")
				active_cells.erase(ck)

	var new_list: Array[Vector2i] = []
	for ck: Vector2i in needed.keys():
		if not active_cells.has(ck) and not in_flight_cells.has(ck):
			new_list.append(ck)
	new_list.sort_custom(func(a: Vector2i, b: Vector2i) -> bool:
		return a.distance_squared_to(center_cell) < b.distance_squared_to(center_cell)
	)
	pending_cells = new_list

func _dispatch_cell(cell_key: Vector2i) -> void:
	if active_cells.has(cell_key) or in_flight_cells.has(cell_key):
		return
	in_flight_cells[cell_key] = true
	var k_xz := Vector2(999999.0, 999999.0)
	var k_rad := 0.0
	if korona_node and is_instance_valid(korona_node):
		k_xz = Vector2(korona_node.global_position.x, korona_node.global_position.z)
		k_rad = 24.0 * korona_node.scale.x
	var has_sample_info := terrain_builder.has_method("get_terrain_sample_info")
	WorkerThreadPool.add_task(func() -> void:
		_worker_build_cell(cell_key, k_xz, k_rad, has_sample_info)
	)

func _worker_build_cell(cell_key: Vector2i, korona_xz: Vector2, korona_rad: float, has_sample_info: bool) -> void:
	if shutting_down:
		return
	var v_cnt := variant_meshes.size()
	var reed_indices: Array[int] = []
	var sedge_indices: Array[int] = []
	for i in range(v_cnt):
		if variant_is_sedge[i]:
			sedge_indices.append(i)
		else:
			reed_indices.append(i)

	var buffers: Array[PackedFloat32Array] = []
	var counts: Array[int] = []
	for _v in range(v_cnt):
		var b := PackedFloat32Array()
		b.resize(clumps_per_cell_per_variant * 12)
		buffers.append(b)
		counts.append(0)

	var x0: float = float(cell_key.x) * cell_size
	var z0: float = float(cell_key.y) * cell_size
	var rng := RandomNumberGenerator.new()
	rng.seed = (int(cell_key.x) * 92837111) ^ (int(cell_key.y) * 689287499)

	var min_y: float = 99999.0
	var max_y: float = -99999.0
	var safe_lim: float = half_map_m * 0.79
	var total_attempts := int(float(clumps_per_cell_per_variant * v_cnt) * 1.45)

	for _attempt in range(total_attempts):
		var wx: float = x0 + rng.randf_range(0.0, cell_size)
		var wz: float = z0 + rng.randf_range(0.0, cell_size)
		var lx: float = wx - t_offset.x
		var lz: float = wz - t_offset.z
		if maxf(absf(lx), absf(lz)) > safe_lim:
			continue
		if korona_rad > 0.0 and Vector2(wx, wz).distance_to(korona_xz) < korona_rad:
			continue
		if lakes_manager and bool(lakes_manager.call("is_point_in_lake", wx, wz, 1.2)):
			continue
		if has_sample_info:
			var s_info: Dictionary = terrain_builder.call("get_terrain_sample_info", wx, wz)
			if bool(s_info.get("is_road", false)):
				continue

		var h0: float = float(terrain_builder.call("_sample_surface_y", lx, lz)) + t_offset.y
		if h0 <= -500.0 or h0 > 142.0:
			continue

		var hx: float = float(terrain_builder.call("_sample_surface_y", lx + 6.0, lz)) + t_offset.y
		var hz: float = float(terrain_builder.call("_sample_surface_y", lx, lz + 6.0)) + t_offset.y
		var slope_vec := Vector3(h0 - hx, 6.0, h0 - hz).normalized()
		var slope: float = 1.0 - clampf(slope_vec.y, 0.0, 1.0)
		if slope > 0.16:
			continue

		var near_water := false
		if lakes_manager:
			near_water = bool(lakes_manager.call("is_point_in_lake", wx, wz, 22.0))
		var wet_v := wet_noise.get_noise_2d(wx, wz)
		var meadow_v := patch_noise.get_noise_2d(wx, wz)

		if not near_water and wet_v < 0.16 and meadow_v < -0.08:
			continue

		var patch_density := smoothstep(-0.08, 0.28, meadow_v) if not near_water else 0.92
		var tuft_density := smoothstep(-0.25, 0.30, clump_noise.get_noise_2d(wx, wz))
		if rng.randf() > patch_density * (0.40 + 0.60 * tuft_density) * (1.0 - slope * 3.5):
			continue

		var choose_sedge := (not sedge_indices.is_empty()) and (near_water or wet_v > 0.12 or reed_indices.is_empty())
		var pool := sedge_indices if choose_sedge else reed_indices
		var v_idx: int = pool[rng.randi() % pool.size()]
		var cur_c: int = counts[v_idx]
		if cur_c >= clumps_per_cell_per_variant:
			continue

		var b := Basis().rotated(Vector3.UP, rng.randf_range(0.0, TAU))
		b = b.slerp(Basis(Quaternion(Vector3.UP, slope_vec)) * b, 0.55)
		var sc_xz: float = rng.randf_range(1.15, 1.65) * grass_width_scale
		var sc_y: float = rng.randf_range(0.84, 1.22) * grass_height_scale
		b = b.scaled(Vector3(sc_xz, sc_y, sc_xz))

		var off := cur_c * 12
		var buf: PackedFloat32Array = buffers[v_idx]
		buf[off + 0] = b.x.x; buf[off + 1] = b.y.x; buf[off + 2] = b.z.x; buf[off + 3] = wx
		buf[off + 4] = b.x.y; buf[off + 5] = b.y.y; buf[off + 6] = b.z.y; buf[off + 7] = h0 - 0.02
		buf[off + 8] = b.x.z; buf[off + 9] = b.y.z; buf[off + 10] = b.z.z; buf[off + 11] = wz
		counts[v_idx] = cur_c + 1
		min_y = minf(min_y, h0 - 0.2)
		max_y = maxf(max_y, h0 + 0.7)

	for v_idx in range(v_cnt):
		var buf: PackedFloat32Array = buffers[v_idx]
		for j in range(counts[v_idx], clumps_per_cell_per_variant):
			var off := j * 12
			for k in range(11):
				buf[off + k] = 0.0
			buf[off + 7] = -5000.0

	job_mutex.lock()
	completed_jobs.append({
		"cell": cell_key,
		"buffers": buffers,
		"counts": counts,
		"aabb": AABB(Vector3(x0 - 2.0, min_y, z0 - 2.0), Vector3(cell_size + 4.0, maxf(2.0, max_y - min_y), cell_size + 4.0))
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
		in_flight_cells.erase(cell_key)
		if absi(cell_key.x - last_center_cell.x) > ring_radius_cells or absi(cell_key.y - last_center_cell.y) > ring_radius_cells or active_cells.has(cell_key):
			continue

		var v_cnt := chunk_pools.size()
		var pool_len := chunk_pools[0].size() if v_cnt > 0 else 0
		var slot_idx := -1
		for s_i in range(pool_len):
			if not chunk_pools[0][s_i].has_meta("cell_key"):
				slot_idx = s_i
				break
		if slot_idx == -1:
			continue

		var buffers: Array = job["buffers"]
		var counts: Array = job["counts"]
		var aabb: AABB = job["aabb"]
		for v_idx in range(v_cnt):
			var mmi: MultiMeshInstance3D = chunk_pools[v_idx][slot_idx]
			mmi.set_meta("cell_key", cell_key)
			mmi.multimesh.buffer = buffers[v_idx]
			if int(counts[v_idx]) > 0:
				mmi.custom_aabb = aabb
				mmi.visible = true
			else:
				mmi.visible = false
		active_cells[cell_key] = slot_idx
