extends Node3D

@export var flowers_glb_path: String = "res://models/karamken_flowers_pack.glb"
@export var cell_size: float = 44.0
@export var ring_radius_cells: int = 2
@export var green_grass_per_cell: int = 520
@export var flower_clumps_per_cell: int = 42
@export var attempts_per_cell: int = 900
@export var view_distance: float = 105.0

var terrain_builder: Node3D
var terrain_mat: ShaderMaterial
var player_node: Node3D
var lakes_manager: Node3D
var korona_node: Node3D
var korona_search_cd: float = 0.0
var variant_meshes: Array[Mesh] = []
var variant_kinds: Array[int] = []
var shared_shaders: Dictionary = {}
var flora_shaders: Array[ShaderMaterial] = []
var chunk_pools: Array[Array] = []
var active_cells: Dictionary = {}
var pending_cells: Array[Vector2i] = []
var in_flight_cells: Dictionary = {}
var last_center_cell := Vector2i(99999, 99999)
var last_actor_pos := Vector3(99999.0, 99999.0, 99999.0)
var last_winter_state: int = -1
var patch_noise: FastNoiseLite
var clump_noise: FastNoiseLite
var flower_patch_noise: FastNoiseLite
var wet_noise: FastNoiseLite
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
	korona_node = root.find_child("KoronaPeakLandmark", true, false) as Node3D
	if not terrain_builder:
		return
	var terrain := terrain_builder.get_node_or_null("SeamlessTerrain") as MeshInstance3D
	if terrain and terrain.material_override is ShaderMaterial:
		terrain_mat = terrain.material_override as ShaderMaterial
	t_offset = terrain_builder.get("terrain_offset") if "terrain_offset" in terrain_builder else Vector3.ZERO
	map_size_m = float(terrain_builder.get("map_size_meters")) if "map_size_meters" in terrain_builder else 61440.0
	half_map_m = map_size_m * 0.5
	if _load_flowers_pack():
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
	for candidate: String in ["player", "Player"]:
		var n := root.get_node_or_null(candidate)
		if n and n is Node3D:
			return n as Node3D
	for ch in root.find_children("*", "CharacterBody3D", true, false):
		if ch is Node3D:
			return ch as Node3D
	return null


func _load_flowers_pack() -> bool:
	if not ResourceLoader.exists(flowers_glb_path):
		push_warning("KaramkenMeadowFlowers: файл не найден -> " + flowers_glb_path)
		return false
	var packed: PackedScene = load(flowers_glb_path)
	if not packed:
		return false
	var temp_root := packed.instantiate()
	var items: Array[MeshInstance3D] = []
	for node in temp_root.find_children("*", "MeshInstance3D", true, false):
		var mi := node as MeshInstance3D
		if mi and mi.mesh:
			items.append(mi)
	items.sort_custom(func(a: MeshInstance3D, b: MeshInstance3D) -> bool:
		return String(a.name) < String(b.name))
	for mi in items:
		var m := mi.mesh.duplicate() as Mesh
		for s in range(m.get_surface_count()):
			var orig_mat := mi.get_active_material(s)
			m.surface_set_material(s, _get_or_create_flower_shader(orig_mat))
		variant_meshes.append(m)
		var k := 0
		var nm := String(mi.name)
		if "Fireweed" in nm:
			k = 1
		elif "Lobelia" in nm:
			k = 2
		elif "GoldenRhododendron" in nm:
			k = 5
		elif "Rhododendron" in nm:
			k = 3
		elif "Pasqueflower" in nm:
			k = 4
		variant_kinds.append(k)
	temp_root.queue_free()
	return not variant_meshes.is_empty()


func _get_or_create_flower_shader(orig: Material) -> ShaderMaterial:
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
uniform float fade_start = 68.0;
uniform float fade_end = 99.0;
varying float v_dist_fade;
varying vec3 v_tint;
void vertex() {
	vec3 world_pos = MODEL_MATRIX[3].xyz;
	float cam_dist = length(world_pos.xz - actor_pos.xz);
	v_dist_fade = 1.0 - smoothstep(fade_start, fade_end, cam_dist);
	float h_ratio = clamp(VERTEX.y * 2.0, 0.0, 1.2);
	float tip_mask = h_ratio * h_ratio;
	float n_s = sin(world_pos.x * 0.27 + world_pos.z * 0.23) * 0.5 + 0.5;
	float shade = 0.76 + 0.22 * n_s;
	v_tint = vec3(shade * 0.94, shade * 0.96, shade * 0.88);
	if (cam_dist < 22.0) {
		float wave = sin(TIME * 1.9 + world_pos.x * 0.52 + world_pos.z * 0.44) * 0.022;
		VERTEX.x += wave * tip_mask;
		VERTEX.z += wave * 0.6 * tip_mask;
		vec2 diff = world_pos.xz - actor_pos.xz;
		if (cam_dist < 0.58 && h_ratio > 0.08) {
			float push = smoothstep(0.58, 0.14, cam_dist) * tip_mask;
			vec2 push_dir = cam_dist > 0.001 ? normalize(diff) : vec2(1.0, 0.0);
			vec2 w_off = push_dir * push * 0.09;
			VERTEX.x += dot(w_off, normalize(MODEL_MATRIX[0].xz));
			VERTEX.z += dot(w_off, normalize(MODEL_MATRIX[2].xz));
			VERTEX.y *= (1.0 - push * 0.14);
		}
	}
	VERTEX.y *= v_dist_fade;
}
void fragment() {
	if (v_dist_fade <= 0.02) discard;
	vec4 col = has_tex ? texture(tex_albedo, UV) : vec4(0.24, 0.38, 0.18, 1.0);
	ALBEDO = col.rgb * v_tint;
	ALPHA = col.a * v_dist_fade;
	ALPHA_SCISSOR_THRESHOLD = 0.44;
	NORMAL = vec3(0.0, 1.0, 0.0);
	ROUGHNESS = 0.94;
	SPECULAR = 0.0;
}
"""
	var smat := ShaderMaterial.new()
	smat.shader = sh
	smat.set_shader_parameter("has_tex", alb != null)
	smat.set_shader_parameter("fade_start", view_distance * 0.65)
	smat.set_shader_parameter("fade_end", view_distance * 0.94)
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
	job_mutex.lock()
	completed_jobs.clear()
	job_mutex.unlock()

	patch_noise = FastNoiseLite.new()
	patch_noise.seed = 51923
	patch_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	patch_noise.fractal_type = FastNoiseLite.FRACTAL_FBM
	patch_noise.fractal_octaves = 2
	patch_noise.frequency = 0.016
	clump_noise = FastNoiseLite.new()
	clump_noise.seed = 63817
	clump_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	clump_noise.frequency = 0.095
	flower_patch_noise = FastNoiseLite.new()
	flower_patch_noise.seed = 77341
	flower_patch_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	flower_patch_noise.frequency = 0.042
	wet_noise = FastNoiseLite.new()
	wet_noise.seed = 28913
	wet_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	wet_noise.frequency = 0.015

	var grid_dim: int = ring_radius_cells * 2 + 1
	var total_cells: int = grid_dim * grid_dim
	var v_cnt := variant_meshes.size()
	for v_idx in range(v_cnt):
		var cap := green_grass_per_cell if variant_kinds[v_idx] == 0 else flower_clumps_per_cell
		var pool_for_variant: Array[MultiMeshInstance3D] = []
		for c_idx in range(total_cells):
			var mm := MultiMesh.new()
			mm.transform_format = MultiMesh.TRANSFORM_3D
			mm.mesh = variant_meshes[v_idx]
			mm.instance_count = cap
			var mmi := MultiMeshInstance3D.new()
			mmi.name = "MeadowFlower_%d_Cell_%d" % [v_idx, c_idx]
			mmi.multimesh = mm
			mmi.visibility_range_end = view_distance
			mmi.visibility_range_end_margin = 16.0
			mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			mmi.visible = false
			add_child(mmi)
			pool_for_variant.append(mmi)
		chunk_pools.append(pool_for_variant)

	print("=== ЛУГ: вариантов %d | ячеек %d | попыток на ячейку %d ===" % [v_cnt, total_cells, attempts_per_cell])

	var start_pos := player_node.global_position if player_node else Vector3.ZERO
	last_center_cell = Vector2i(int(floorf(start_pos.x / cell_size)), int(floorf(start_pos.z / cell_size)))
	_schedule_ring(last_center_cell)
	for _s in range(6):
		if pending_cells.is_empty():
			break
		_dispatch_cell(pending_cells.pop_front())


func _process(delta: float) -> void:
	if not terrain_builder or chunk_pools.is_empty():
		return
	if not player_node or not is_instance_valid(player_node):
		var root := get_tree().current_scene
		if root:
			player_node = _find_player(root)
	# Поиск Короны не каждый кадр — иначе полный обход 2400 узлов постоянно
	if not korona_node or not is_instance_valid(korona_node):
		korona_search_cd -= delta
		if korona_search_cd <= 0.0:
			korona_search_cd = 2.0
			var root2 := get_tree().current_scene
			if root2:
				korona_node = root2.find_child("KoronaPeakLandmark", true, false) as Node3D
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
	if p_pos.distance_squared_to(last_actor_pos) > 0.0025:
		last_actor_pos = p_pos
		for smat in flora_shaders:
			if smat:
				smat.set_shader_parameter("actor_pos", p_pos)
	var cur_cell := Vector2i(int(floorf(p_pos.x / cell_size)), int(floorf(p_pos.z / cell_size)))
	if cur_cell != last_center_cell:
		last_center_cell = cur_cell
		_schedule_ring(cur_cell)
	if not pending_cells.is_empty() and in_flight_cells.size() < 1:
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
		return a.distance_squared_to(center_cell) < b.distance_squared_to(center_cell))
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
	WorkerThreadPool.add_task(func() -> void:
		_worker_build_cell(cell_key, k_xz, k_rad))


func _worker_build_cell(cell_key: Vector2i, korona_xz: Vector2, korona_rad: float) -> void:
	if shutting_down:
		return
	var v_cnt := variant_meshes.size()
	var kind_pools: Dictionary = {0: [], 1: [], 2: [], 3: [], 4: [], 5: []}
	var capacities: Array[int] = []
	var buffers: Array[PackedFloat32Array] = []
	var counts: Array[int] = []
	for i in range(v_cnt):
		var k: int = variant_kinds[i]
		kind_pools[k].append(i)
		var cap := green_grass_per_cell if k == 0 else flower_clumps_per_cell
		capacities.append(cap)
		var b := PackedFloat32Array()
		b.resize(cap * 12)
		buffers.append(b)
		counts.append(0)

	var x0: float = float(cell_key.x) * cell_size
	var z0: float = float(cell_key.y) * cell_size
	var rng := RandomNumberGenerator.new()
	rng.seed = (int(cell_key.x) * 41928371) ^ (int(cell_key.y) * 81927361)
	var min_y: float = 99999.0
	var max_y: float = -99999.0
	var safe_lim: float = half_map_m * 0.79
	var ox: float = t_offset.x
	var oz: float = t_offset.z
	var oy: float = t_offset.y

	for _attempt in range(attempts_per_cell):
		var wx: float = x0 + rng.randf_range(0.0, cell_size)
		var wz: float = z0 + rng.randf_range(0.0, cell_size)
		var lx: float = wx - ox
		var lz: float = wz - oz
		if maxf(absf(lx), absf(lz)) > safe_lim:
			continue
		if korona_rad > 0.0 and Vector2(wx, wz).distance_to(korona_xz) < korona_rad:
			continue
		# Прямые выборки высот вместо get_terrain_sample_info:
		# нет создания Dictionary и нет 11 выборок на каждую попытку.
		var h0: float = float(terrain_builder.call("_sample_surface_y", lx, lz)) + oy
		if h0 <= -500.0 or h0 > 215.0:
			continue
		var hx: float = float(terrain_builder.call("_sample_surface_y", lx + 6.0, lz)) + oy
		var hz: float = float(terrain_builder.call("_sample_surface_y", lx, lz + 6.0)) + oy
		var slope_vec := Vector3(h0 - hx, 6.0, h0 - hz).normalized()
		var slope: float = 1.0 - clampf(slope_vec.y, 0.0, 1.0)
		if slope > 0.34:
			continue
		var near_water := false
		if lakes_manager:
			if bool(lakes_manager.call("is_point_in_lake", wx, wz, 1.2)):
				continue
			near_water = bool(lakes_manager.call("is_point_in_lake", wx, wz, 26.0))
		var wet_v := wet_noise.get_noise_2d(wx, wz)
		var meadow_v := patch_noise.get_noise_2d(wx, wz)
		var chosen_kind := -1
		if h0 > 65.0 and slope >= 0.12:
			var flw_v := flower_patch_noise.get_noise_2d(wx, wz)
			if flw_v > 0.08 and rng.randf() < 0.52:
				var r_pick := rng.randf()
				if r_pick < 0.48:
					chosen_kind = 5
				elif r_pick < 0.78:
					chosen_kind = 3
				else:
					chosen_kind = 4
		elif h0 <= 152.0 and slope <= 0.21:
			var flw_v2 := flower_patch_noise.get_noise_2d(wx, wz)
			if flw_v2 > 0.20 and rng.randf() < 0.20:
				if near_water or wet_v > 0.16:
					chosen_kind = 2
				elif h0 < 130.0:
					chosen_kind = 1 if rng.randf() < 0.78 else 4
			elif meadow_v > -0.42 or near_water:
				var macro_p := smoothstep(-0.42, 0.10, meadow_v) if not near_water else 0.98
				var micro_c := smoothstep(-0.35, 0.25, clump_noise.get_noise_2d(wx, wz))
				if rng.randf() < macro_p * (0.65 + 0.35 * micro_c) * (1.0 - slope * 1.8):
					chosen_kind = 0
		if chosen_kind == -1:
			continue
		var pool: Array = kind_pools[chosen_kind]
		if pool.is_empty():
			continue
		var v_idx: int = pool[rng.randi() % pool.size()]
		var cur_c: int = counts[v_idx]
		if cur_c >= capacities[v_idx]:
			continue
		var b := Basis().rotated(Vector3.UP, rng.randf_range(0.0, TAU))
		b = b.slerp(Basis(Quaternion(Vector3.UP, slope_vec)) * b, 0.55)
		var sc_xz: float = rng.randf_range(0.56, 0.82) if chosen_kind == 0 else rng.randf_range(0.88, 1.22)
		var sc_y: float = rng.randf_range(0.58, 0.82) if chosen_kind == 0 else rng.randf_range(0.82, 1.12)
		b = b.scaled(Vector3(sc_xz, sc_y, sc_xz))
		var off := cur_c * 12
		var buf: PackedFloat32Array = buffers[v_idx]
		# Локальные трансформы: узел стоит в центре ячейки
		buf[off + 0] = b.x.x; buf[off + 1] = b.y.x; buf[off + 2] = b.z.x; buf[off + 3] = wx - x0
		buf[off + 4] = b.x.y; buf[off + 5] = b.y.y; buf[off + 6] = b.z.y; buf[off + 7] = h0 - 0.015
		buf[off + 8] = b.x.z; buf[off + 9] = b.y.z; buf[off + 10] = b.z.z; buf[off + 11] = wz - z0
		counts[v_idx] = cur_c + 1
		min_y = minf(min_y, h0 - 0.2)
		max_y = maxf(max_y, h0 + 0.8)

	for v_idx in range(v_cnt):
		var buf2: PackedFloat32Array = buffers[v_idx]
		for j in range(counts[v_idx], capacities[v_idx]):
			var off2 := j * 12
			for k in range(11):
				buf2[off2 + k] = 0.0
			buf2[off2 + 7] = -5000.0

	job_mutex.lock()
	completed_jobs.append({
		"cell": cell_key,
		"origin": Vector3(x0, 0.0, z0),
		"buffers": buffers,
		"counts": counts,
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
		if buffers.size() != v_cnt:
			continue
		var mismatch := false
		for v_idx in range(v_cnt):
			var pfa: PackedFloat32Array = buffers[v_idx]
			if pfa.size() != chunk_pools[v_idx][slot_idx].multimesh.instance_count * 12:
				mismatch = true
				break
		if mismatch:
			continue
		var counts: Array = job["counts"]
		var aabb: AABB = job["aabb"]
		var origin: Vector3 = job["origin"]
		for v_idx in range(v_cnt):
			var mmi: MultiMeshInstance3D = chunk_pools[v_idx][slot_idx]
			mmi.position = origin
			mmi.set_meta("cell_key", cell_key)
			mmi.multimesh.buffer = buffers[v_idx]
			if int(counts[v_idx]) > 0:
				mmi.custom_aabb = aabb
				mmi.visible = true
			else:
				mmi.visible = false
		active_cells[cell_key] = slot_idx
