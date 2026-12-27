extends Node3D

@export var rocks_pack_path: String = "res://models/karamken_rocks_pack.glb"
@export var cell_size: float = 128.0
@export var ring_radius_cells: int = 2
@export var river_rocks_per_variant: int = 14
@export var kurum_rocks_per_variant: int = 30
@export var mtn_rocks_per_variant: int = 28
@export var ridge_cell_size: float = 32.0
@export var ridge_ring_radius_cells: int = 2
@export var ridge_rocks_per_variant: int = 22

var terrain_builder: Node3D
var player_node: Node3D
var lakes_manager: Node3D
var rock_materials: Array[ShaderMaterial] = []
var river_meshes: Array[Mesh] = []
var river_extents: Array[Vector3] = []
var kurum_meshes: Array[Mesh] = []
var kurum_extents: Array[Vector3] = []
var mtn_meshes: Array[Mesh] = []
var mtn_extents: Array[Vector3] = []
var pool_nodes: Array[MultiMeshInstance3D] = []
var active_cells: Dictionary = {}
var pending_cells: Array[Vector2i] = []
var in_flight_cells: Dictionary = {}
var last_center_cell := Vector2i(99999, 99999)
var ridge_pool_nodes: Array[MultiMeshInstance3D] = []
var ridge_active_cells: Dictionary = {}
var ridge_pending_cells: Array[Vector2i] = []
var ridge_in_flight: Dictionary = {}
var last_ridge_cell := Vector2i(99999, 99999)
var ridge_mode_active: bool = false
var last_winter_state: int = -1
var job_mutex := Mutex.new()
var completed_jobs: Array[Dictionary] = []
var shutting_down: bool = false
var rock_colliders_by_cell: Dictionary = {}
var ridge_colliders_by_cell: Dictionary = {}
var collider_pool: Array[CollisionShape3D] = []
var rock_collider_body: StaticBody3D
var last_col_cell := Vector2i(99999, 99999)
var cluster_noise: FastNoiseLite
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
	t_offset = terrain_builder.get("terrain_offset") if "terrain_offset" in terrain_builder else Vector3.ZERO
	_init_rocks_streaming()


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
	if not terrain_builder or pool_nodes.is_empty():
		return
	if not player_node or not is_instance_valid(player_node):
		var root := get_tree().current_scene
		if root:
			player_node = _find_player(root)
	_flush_completed_jobs(1)

	var winter_on := false
	var terrain := terrain_builder.get_node_or_null("SeamlessTerrain") as MeshInstance3D
	if terrain and terrain.material_override is ShaderMaterial:
		var w_param = (terrain.material_override as ShaderMaterial).get_shader_parameter("is_winter")
		winter_on = bool(w_param) if w_param != null else false
	var w_int := 1 if winter_on else 0
	if w_int != last_winter_state:
		last_winter_state = w_int
		for rmat in rock_materials:
			if rmat:
				rmat.set_shader_parameter("is_winter", winter_on)

	var p_pos := player_node.global_position if player_node else Vector3.ZERO
	var c_cell := Vector2i(int(floorf(p_pos.x / cell_size)), int(floorf(p_pos.z / cell_size)))
	if c_cell != last_center_cell:
		last_center_cell = c_cell
		_schedule_ring_update(c_cell)
	if not pending_cells.is_empty() and in_flight_cells.size() < 1:
		_dispatch_cell(pending_cells.pop_front())

	var r_cell := Vector2i(int(floorf(p_pos.x / ridge_cell_size)), int(floorf(p_pos.z / ridge_cell_size)))
	var want_ridge := (p_pos.y > 195.0)
	if want_ridge != ridge_mode_active:
		ridge_mode_active = want_ridge
		if not ridge_mode_active:
			for mmi in ridge_pool_nodes:
				mmi.visible = false
			ridge_active_cells.clear()
			ridge_pending_cells.clear()
			ridge_colliders_by_cell.clear()
			last_ridge_cell = Vector2i(99999, 99999)
			_update_nearby_rock_colliders(c_cell, r_cell)

	var ridge_changed := false
	if ridge_mode_active:
		if r_cell != last_ridge_cell:
			ridge_changed = true
			last_ridge_cell = r_cell
			_schedule_ridge_ring_update(r_cell)
		if not ridge_pending_cells.is_empty() and ridge_in_flight.size() < 1:
			_dispatch_ridge_cell(ridge_pending_cells.pop_front())

	if c_cell != last_col_cell or ridge_changed:
		last_col_cell = c_cell
		_update_nearby_rock_colliders(c_cell, r_cell)


func _wrap_rock_material_with_snow(orig_mat: Material) -> ShaderMaterial:
	var alb_tex: Texture2D = null
	var nrm_tex: Texture2D = null
	if orig_mat is BaseMaterial3D:
		var bm := orig_mat as BaseMaterial3D
		alb_tex = bm.albedo_texture
		nrm_tex = bm.normal_texture
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode blend_mix, depth_draw_opaque, cull_back, diffuse_lambert, specular_disabled;
uniform sampler2D alb_tex : source_color, filter_nearest_mipmap, repeat_disable;
uniform sampler2D nrm_tex : hint_normal, filter_nearest_mipmap, repeat_disable;
uniform bool has_nrm = false;
uniform bool is_winter = false;
varying vec3 v_world_n;
varying vec3 v_world_p;
void vertex() {
	v_world_p = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	v_world_n = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
}
void fragment() {
	vec3 raw_col = texture(alb_tex, UV).rgb;
	float luma = dot(raw_col, vec3(0.299, 0.587, 0.114));
	vec3 muted_col = mix(vec3(luma), raw_col, 0.36) * 0.68;
	float yellow_excess = max(0.0, (muted_col.r + muted_col.g) * 0.5 - muted_col.b * 1.15);
	muted_col = mix(muted_col, vec3(luma * 0.78, luma * 0.80, luma * 0.76), clamp(yellow_excess * 2.5, 0.0, 0.78));
	float lichen_patch = sin(v_world_p.x * 2.3 + v_world_p.z * 1.9) * sin(v_world_p.y * 3.1 - v_world_p.x * 1.4);
	vec3 lichen_col = mix(vec3(0.14, 0.14, 0.15), vec3(0.28, 0.27, 0.26), smoothstep(0.15, 0.85, v_world_n.y));
	muted_col = mix(muted_col, lichen_col, smoothstep(0.25, 0.75, lichen_patch) * 0.34);
	float dist = length(v_world_p - CAMERA_POSITION_WORLD);
	float near_fade = 1.0 - smoothstep(45.0, 180.0, dist);
	if (has_nrm) {
		NORMAL_MAP = texture(nrm_tex, UV).rgb;
		NORMAL_MAP_DEPTH = 0.85 * near_fade;
	}
	if (is_winter) {
		float top_snow = smoothstep(0.32, 0.72, v_world_n.y);
		ALBEDO = mix(muted_col * 0.88, vec3(0.76, 0.83, 0.92), top_snow * 0.92);
		ROUGHNESS = mix(0.94, 0.86, top_snow);
	} else {
		ALBEDO = muted_col;
		ROUGHNESS = 0.95;
	}
}
"""
	var smat := ShaderMaterial.new()
	smat.shader = sh
	if alb_tex:
		smat.set_shader_parameter("alb_tex", alb_tex)
	if nrm_tex:
		smat.set_shader_parameter("nrm_tex", nrm_tex)
		smat.set_shader_parameter("has_nrm", true)
	rock_materials.append(smat)
	return smat


func _init_rocks_streaming() -> void:
	for ch in get_children():
		remove_child(ch)
		ch.queue_free()
	rock_materials.clear()
	river_meshes.clear()
	river_extents.clear()
	kurum_meshes.clear()
	kurum_extents.clear()
	mtn_meshes.clear()
	mtn_extents.clear()
	pool_nodes.clear()
	active_cells.clear()
	pending_cells.clear()
	in_flight_cells.clear()
	ridge_pool_nodes.clear()
	ridge_active_cells.clear()
	ridge_pending_cells.clear()
	ridge_in_flight.clear()
	rock_colliders_by_cell.clear()
	ridge_colliders_by_cell.clear()
	collider_pool.clear()
	last_center_cell = Vector2i(99999, 99999)
	last_ridge_cell = Vector2i(99999, 99999)
	last_col_cell = Vector2i(99999, 99999)
	ridge_mode_active = false
	job_mutex.lock()
	completed_jobs.clear()
	job_mutex.unlock()

	if not ResourceLoader.exists(rocks_pack_path):
		return
	var packed: PackedScene = load(rocks_pack_path)
	if not packed:
		return
	var temp_root := packed.instantiate()
	var mat_cache := {}
	for node in temp_root.find_children("*", "MeshInstance3D", true, false):
		var mi := node as MeshInstance3D
		if not mi or not mi.mesh:
			continue
		var m_copy := mi.mesh.duplicate() as Mesh
		if m_copy.get_surface_count() > 0:
			var orig_mat := m_copy.surface_get_material(0)
			if orig_mat:
				var key := orig_mat.get_rid().get_id()
				if not mat_cache.has(key):
					mat_cache[key] = _wrap_rock_material_with_snow(orig_mat)
				m_copy.surface_set_material(0, mat_cache[key])
		var aabb := m_copy.get_aabb()
		var top_h := maxf(0.04, aabb.position.y + aabb.size.y)
		var ext := Vector3(aabb.size.x * 0.65, top_h * 0.65, aabb.size.z * 0.65)
		var n_low: String = String(mi.name).to_lower()
		if n_low.begins_with("river") and river_meshes.size() < 3:
			river_meshes.append(m_copy)
			river_extents.append(ext)
		elif n_low.begins_with("kurum") and kurum_meshes.size() < 3:
			kurum_meshes.append(m_copy)
			kurum_extents.append(ext)
		elif n_low.begins_with("mountain") and mtn_meshes.size() < 3:
			mtn_meshes.append(m_copy)
			mtn_extents.append(ext)
	temp_root.queue_free()
	if river_meshes.is_empty() and kurum_meshes.is_empty() and mtn_meshes.is_empty():
		return

	cluster_noise = FastNoiseLite.new()
	cluster_noise.seed = 9091
	cluster_noise.frequency = 0.0065

	var grid_dim: int = ring_radius_cells * 2 + 1
	var total_cells: int = grid_dim * grid_dim
	for c_idx in range(total_cells):
		for i in range(river_meshes.size()):
			_create_pool_mmi(river_meshes[i], river_rocks_per_variant, 180.0, 0, i, c_idx)
		for i in range(kurum_meshes.size()):
			_create_pool_mmi(kurum_meshes[i], kurum_rocks_per_variant, 380.0, 1, i, c_idx)
		for i in range(mtn_meshes.size()):
			_create_pool_mmi(mtn_meshes[i], mtn_rocks_per_variant, 580.0, 2, i, c_idx)

	var r_dim: int = ridge_ring_radius_cells * 2 + 1
	var ridge_src := mtn_meshes if not mtn_meshes.is_empty() else kurum_meshes
	for rc_idx in range(r_dim * r_dim):
		for i in range(ridge_src.size()):
			var mm := MultiMesh.new()
			mm.transform_format = MultiMesh.TRANSFORM_3D
			mm.mesh = ridge_src[i]
			mm.instance_count = ridge_rocks_per_variant
			var mmi := MultiMeshInstance3D.new()
			mmi.name = "RidgeKurum_%d_%d" % [i, rc_idx]
			mmi.multimesh = mm
			mmi.visibility_range_end = 110.0
			mmi.visibility_range_end_margin = 18.0
			mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			mmi.visible = false
			add_child(mmi)
			ridge_pool_nodes.append(mmi)

	rock_collider_body = StaticBody3D.new()
	rock_collider_body.name = "NearbyRockColliders"
	add_child(rock_collider_body)
	for _p in range(150):
		var cs := CollisionShape3D.new()
		var box := BoxShape3D.new()
		box.size = Vector3(0.5, 0.25, 0.5)
		cs.shape = box
		cs.disabled = true
		rock_collider_body.add_child(cs)
		collider_pool.append(cs)

	var start_pos := player_node.global_position if player_node else Vector3.ZERO
	last_center_cell = Vector2i(int(floorf(start_pos.x / cell_size)), int(floorf(start_pos.z / cell_size)))
	last_col_cell = last_center_cell
	_schedule_ring_update(last_center_cell)
	for _init_step in range(6):
		if pending_cells.is_empty():
			break
		_dispatch_cell(pending_cells.pop_front())
	print("=== КАМНИ: ячеек %d | узлов %d | попыток на ячейку %d ===" % [
		total_cells, pool_nodes.size(),
		3 * (river_rocks_per_variant + kurum_rocks_per_variant + mtn_rocks_per_variant)])


func _create_pool_mmi(mesh: Mesh, inst_cnt: int, vis_d: float, cat: int, v_idx: int, c_idx: int) -> void:
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.mesh = mesh
	mm.instance_count = inst_cnt
	var mmi := MultiMeshInstance3D.new()
	mmi.name = "RockPool%d_%d_%d" % [cat, v_idx, c_idx]
	mmi.multimesh = mm
	mmi.visibility_range_end = vis_d
	mmi.visibility_range_end_margin = vis_d * 0.2
	mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	mmi.set_meta("rock_cat", cat)
	mmi.set_meta("rock_var", v_idx)
	mmi.visible = false
	add_child(mmi)
	pool_nodes.append(mmi)


func _schedule_ring_update(center_cell: Vector2i) -> void:
	var needed: Dictionary = {}
	for dx in range(-ring_radius_cells, ring_radius_cells + 1):
		for dz in range(-ring_radius_cells, ring_radius_cells + 1):
			needed[Vector2i(center_cell.x + dx, center_cell.y + dz)] = true
	for mmi in pool_nodes:
		if mmi.visible:
			var cell_key: Vector2i = mmi.get_meta("cell_key", Vector2i(99999, 99999))
			if not needed.has(cell_key):
				mmi.visible = false
				active_cells.erase(cell_key)
				rock_colliders_by_cell.erase(cell_key)
	var new_list: Array[Vector2i] = []
	for cell_key: Vector2i in needed.keys():
		if not active_cells.has(cell_key) and not in_flight_cells.has(cell_key):
			new_list.append(cell_key)
	new_list.sort_custom(func(a: Vector2i, b: Vector2i) -> bool:
		return a.distance_squared_to(center_cell) < b.distance_squared_to(center_cell))
	pending_cells = new_list


func _schedule_ridge_ring_update(center_cell: Vector2i) -> void:
	var needed: Dictionary = {}
	for dx in range(-ridge_ring_radius_cells, ridge_ring_radius_cells + 1):
		for dz in range(-ridge_ring_radius_cells, ridge_ring_radius_cells + 1):
			needed[Vector2i(center_cell.x + dx, center_cell.y + dz)] = true
	for mmi in ridge_pool_nodes:
		if mmi.visible:
			var cell_key: Vector2i = mmi.get_meta("cell_key", Vector2i(99999, 99999))
			if not needed.has(cell_key):
				mmi.visible = false
				ridge_active_cells.erase(cell_key)
				ridge_colliders_by_cell.erase(cell_key)
	var new_list: Array[Vector2i] = []
	for cell_key: Vector2i in needed.keys():
		if not ridge_active_cells.has(cell_key) and not ridge_in_flight.has(cell_key):
			new_list.append(cell_key)
	new_list.sort_custom(func(a: Vector2i, b: Vector2i) -> bool:
		return a.distance_squared_to(center_cell) < b.distance_squared_to(center_cell))
	ridge_pending_cells = new_list


func _dispatch_cell(cell_key: Vector2i) -> void:
	if active_cells.has(cell_key) or in_flight_cells.has(cell_key):
		return
	in_flight_cells[cell_key] = true
	var r_cnt: int = river_meshes.size()
	var k_cnt: int = kurum_meshes.size()
	var m_cnt: int = mtn_meshes.size()
	WorkerThreadPool.add_task(func() -> void:
		_worker_build_cell(cell_key, r_cnt, k_cnt, m_cnt))


func _dispatch_ridge_cell(cell_key: Vector2i) -> void:
	if ridge_active_cells.has(cell_key) or ridge_in_flight.has(cell_key):
		return
	ridge_in_flight[cell_key] = true
	var v_cnt: int = mtn_meshes.size() if not mtn_meshes.is_empty() else kurum_meshes.size()
	WorkerThreadPool.add_task(func() -> void:
		_worker_build_ridge_cell(cell_key, v_cnt))


func _worker_build_cell(cell_key: Vector2i, r_cnt: int, k_cnt: int, m_cnt: int) -> void:
	if shutting_down:
		return
	var x0: float = float(cell_key.x) * cell_size
	var z0: float = float(cell_key.y) * cell_size

	# ОДИН запрос признаков на всю ячейку вместо 672.
	# valley и rock считаются по окрестности 240 м — внутри 128 м они те же.
	var cx: float = x0 + cell_size * 0.5
	var cz: float = z0 + cell_size * 0.5
	var cinfo: Dictionary = terrain_builder.call("get_terrain_sample_info", cx, cz)
	var cell_valley: float = float(cinfo.get("valley", 0.0))
	var cell_rock: float = float(cinfo.get("rock", 1.0))
	var cell_road: bool = bool(cinfo.get("is_road", false))
	var cell_h: float = float(cinfo.get("y", -999.0))

	var cell_boxes: Array[Dictionary] = []
	var bufs: Array[PackedFloat32Array] = []
	var placed_list: Array[int] = []
	var aabbs: Array[AABB] = []
	var specs: Array = []
	for i in range(r_cnt):
		specs.append([0, i, river_rocks_per_variant])
	for i in range(k_cnt):
		specs.append([1, i, kurum_rocks_per_variant])
	for i in range(m_cnt):
		specs.append([2, i, mtn_rocks_per_variant])

	var ox: float = t_offset.x
	var oz: float = t_offset.z
	var oy: float = t_offset.y

	for sp in specs:
		var cat: int = sp[0]
		var v_idx: int = sp[1]
		var count: int = sp[2]
		var buf := PackedFloat32Array()
		buf.resize(count * 12)
		var rng := RandomNumberGenerator.new()
		rng.seed = (int(cell_key.x) * 81239) ^ (int(cell_key.y) * 34913) ^ (cat * 1973 + v_idx * 6151)
		var placed: int = 0
		var min_y: float = 99999.0
		var max_y: float = -99999.0
		for j in range(count):
			var off: int = j * 12
			var wx: float = x0 + rng.randf_range(0.0, cell_size)
			var wz: float = z0 + rng.randf_range(0.0, cell_size)
			var valid: bool = not cell_road
			var h0: float = cell_h
			var slope: float = 1.0
			var slope_vec := Vector3.UP
			var near_lake := false
			if valid:
				var lx: float = wx - ox
				var lz: float = wz - oz
				h0 = float(terrain_builder.call("_sample_surface_y", lx, lz)) + oy
				if h0 <= -500.0:
					valid = false
				else:
					var hx: float = float(terrain_builder.call("_sample_surface_y", lx + 3.0, lz)) + oy
					var hz: float = float(terrain_builder.call("_sample_surface_y", lx, lz + 3.0)) + oy
					slope_vec = Vector3(h0 - hx, 3.0, h0 - hz).normalized()
					slope = 1.0 - clampf(slope_vec.y, 0.0, 1.0)
			if valid and lakes_manager:
				near_lake = bool(lakes_manager.call("is_point_in_lake", wx, wz, 8.5))
				if near_lake and bool(lakes_manager.call("is_point_in_lake", wx, wz, 1.5)):
					valid = false
			var sx: float = 0.2
			var sy: float = 0.2
			var sz: float = 0.2
			var rot_b := Basis()
			if valid:
				var patch_val: float = cluster_noise.get_noise_2d(wx, wz)
				if cat == 0:
					if h0 > 190.0 or (cell_valley < 0.30 and not near_lake) or slope > 0.18 or patch_val < -0.85 or rng.randf() > (0.88 if near_lake else 0.72):
						valid = false
					else:
						sx = rng.randf_range(0.10, 0.34)
						sy = sx * rng.randf_range(0.68, 0.98)
						sz = sx * rng.randf_range(0.85, 1.15)
						rot_b = Basis().rotated(Vector3.UP, rng.randf_range(0.0, TAU))
						rot_b = rot_b.slerp(Basis(Quaternion(Vector3.UP, slope_vec)) * rot_b, 0.78)
						if sx > 0.24:
							var e := river_extents[v_idx]
							cell_boxes.append({"pos": Vector3(wx, h0, wz), "size": Vector3(e.x * sx, e.y * sy, e.z * sz), "rot": rot_b})
				elif cat == 1:
					var in_valley: bool = (cell_valley >= 0.45 and slope <= 0.16 and h0 < 150.0)
					var high_k: float = smoothstep(130.0, 260.0, h0)
					var prob_k: float = (0.34 + (0.26 if near_lake else 0.0)) if in_valley else clampf(0.60 + high_k * 0.40 + cell_rock * 0.30, 0.0, 0.99)
					if rng.randf() > prob_k:
						valid = false
					else:
						var base_k := rng.randf_range(0.18, 0.44) if in_valley else rng.randf_range(0.24, 0.52)
						sx = base_k * rng.randf_range(0.82, 1.30)
						sy = base_k * rng.randf_range(0.65, 1.12)
						sz = base_k * rng.randf_range(0.82, 1.30)
						rot_b = Basis().rotated(Vector3.UP, rng.randf_range(0.0, TAU)).rotated(Vector3.RIGHT, rng.randf_range(-0.35, 0.35))
						rot_b = rot_b.slerp(Basis(Quaternion(Vector3.UP, slope_vec)) * rot_b, 0.62)
						if base_k > 0.28:
							var e2 := kurum_extents[v_idx]
							cell_boxes.append({"pos": Vector3(wx, h0, wz), "size": Vector3(e2.x * sx, e2.y * sy, e2.z * sz), "rot": rot_b})
				else:
					var in_valley2: bool = (cell_valley >= 0.45 and slope <= 0.16 and h0 < 150.0)
					var high_rock: float = smoothstep(140.0, 260.0, h0)
					var prob_m: float = (0.20 + (0.20 if near_lake else 0.0)) if in_valley2 else clampf(0.52 + high_rock * 0.52 + cell_rock * 0.25, 0.0, 0.99)
					if rng.randf() > prob_m:
						valid = false
					else:
						var base_m := rng.randf_range(0.20, 0.42) if in_valley2 else rng.randf_range(0.26, 0.58)
						sx = base_m * rng.randf_range(0.80, 1.35)
						sy = base_m * rng.randf_range(0.60, 1.10)
						sz = base_m * rng.randf_range(0.80, 1.35)
						rot_b = Basis().rotated(Vector3.UP, rng.randf_range(0.0, TAU)).rotated(Vector3.RIGHT, rng.randf_range(-0.42, 0.42))
						rot_b = rot_b.slerp(Basis(Quaternion(Vector3.UP, slope_vec)) * rot_b, 0.42 if in_valley2 else 0.32)
						var e3 := mtn_extents[v_idx]
						cell_boxes.append({"pos": Vector3(wx, h0, wz), "size": Vector3(e3.x * sx, e3.y * sy, e3.z * sz), "rot": rot_b})
			if not valid:
				for k in range(11):
					buf[off + k] = 0.0
				buf[off + 7] = -5000.0
				continue
			var b := rot_b.scaled(Vector3(sx, sy, sz))
			var wy: float = h0 - 0.08
			min_y = minf(min_y, wy - 0.6)
			max_y = maxf(max_y, wy + 2.8)
			buf[off + 0] = b.x.x; buf[off + 1] = b.y.x; buf[off + 2] = b.z.x; buf[off + 3] = wx - x0
			buf[off + 4] = b.x.y; buf[off + 5] = b.y.y; buf[off + 6] = b.z.y; buf[off + 7] = wy
			buf[off + 8] = b.x.z; buf[off + 9] = b.y.z; buf[off + 10] = b.z.z; buf[off + 11] = wz - z0
			placed += 1
		bufs.append(buf)
		placed_list.append(placed)
		aabbs.append(AABB(Vector3(-4.0, min_y, -4.0), Vector3(cell_size + 8.0, maxf(4.0, max_y - min_y), cell_size + 8.0)))

	job_mutex.lock()
	completed_jobs.append({"kind": "main", "cell": cell_key, "origin": Vector3(x0, 0.0, z0),
		"bufs": bufs, "placed": placed_list, "aabbs": aabbs, "boxes": cell_boxes})
	job_mutex.unlock()


func _worker_build_ridge_cell(cell_key: Vector2i, v_cnt: int) -> void:
	if shutting_down:
		return
	var x0: float = float(cell_key.x) * ridge_cell_size
	var z0: float = float(cell_key.y) * ridge_cell_size
	var cx: float = x0 + ridge_cell_size * 0.5
	var cz: float = z0 + ridge_cell_size * 0.5
	var cinfo: Dictionary = terrain_builder.call("get_terrain_sample_info", cx, cz)
	var cell_valley: float = float(cinfo.get("valley", 0.0))
	var cell_rock: float = float(cinfo.get("rock", 1.0))
	var cell_boxes: Array[Dictionary] = []
	var bufs: Array[PackedFloat32Array] = []
	var placed_list: Array[int] = []
	var aabbs: Array[AABB] = []
	var ext_src := mtn_extents if not mtn_extents.is_empty() else kurum_extents
	var ox: float = t_offset.x
	var oz: float = t_offset.z
	var oy: float = t_offset.y
	for v_idx in range(v_cnt):
		var count: int = ridge_rocks_per_variant
		var buf := PackedFloat32Array()
		buf.resize(count * 12)
		var rng := RandomNumberGenerator.new()
		rng.seed = (int(cell_key.x) * 92471) ^ (int(cell_key.y) * 51893) ^ (v_idx * 7331)
		var placed: int = 0
		var min_y: float = 99999.0
		var max_y: float = -99999.0
		for j in range(count):
			var off: int = j * 12
			var wx: float = x0 + rng.randf_range(0.0, ridge_cell_size)
			var wz: float = z0 + rng.randf_range(0.0, ridge_cell_size)
			var lx: float = wx - ox
			var lz: float = wz - oz
			var h0: float = float(terrain_builder.call("_sample_surface_y", lx, lz)) + oy
			var high_t: float = smoothstep(195.0, 310.0, h0)
			var prob: float = clampf(high_t * (0.52 + cell_rock * 0.35 + (1.0 - cell_valley) * 0.25), 0.0, 0.96)
			if h0 <= 195.0 or rng.randf() > prob:
				for k in range(11):
					buf[off + k] = 0.0
				buf[off + 7] = -5000.0
				continue
			var hx: float = float(terrain_builder.call("_sample_surface_y", lx + 3.0, lz)) + oy
			var hz: float = float(terrain_builder.call("_sample_surface_y", lx, lz + 3.0)) + oy
			var slope_vec := Vector3(h0 - hx, 3.0, h0 - hz).normalized()
			var base_s: float = rng.randf_range(0.22, 0.52)
			var sx: float = base_s * rng.randf_range(0.80, 1.30)
			var sy: float = base_s * rng.randf_range(0.55, 1.05)
			var sz: float = base_s * rng.randf_range(0.80, 1.30)
			var rot_b := Basis().rotated(Vector3.UP, rng.randf_range(0.0, TAU)).rotated(Vector3.RIGHT, rng.randf_range(-0.48, 0.48)).rotated(Vector3.FORWARD, rng.randf_range(-0.48, 0.48))
			rot_b = rot_b.slerp(Basis(Quaternion(Vector3.UP, slope_vec)) * rot_b, 0.28)
			if base_s > 0.28:
				var e := ext_src[v_idx]
				cell_boxes.append({"pos": Vector3(wx, h0, wz), "size": Vector3(e.x * sx, e.y * sy, e.z * sz), "rot": rot_b})
			var b := rot_b.scaled(Vector3(sx, sy, sz))
			var wy: float = h0 - 0.08
			min_y = minf(min_y, wy - 0.6)
			max_y = maxf(max_y, wy + 2.5)
			buf[off + 0] = b.x.x; buf[off + 1] = b.y.x; buf[off + 2] = b.z.x; buf[off + 3] = wx - x0
			buf[off + 4] = b.x.y; buf[off + 5] = b.y.y; buf[off + 6] = b.z.y; buf[off + 7] = wy
			buf[off + 8] = b.x.z; buf[off + 9] = b.y.z; buf[off + 10] = b.z.z; buf[off + 11] = wz - z0
			placed += 1
		bufs.append(buf)
		placed_list.append(placed)
		aabbs.append(AABB(Vector3(-3.0, min_y, -3.0), Vector3(ridge_cell_size + 6.0, maxf(4.0, max_y - min_y), ridge_cell_size + 6.0)))

	job_mutex.lock()
	completed_jobs.append({"kind": "ridge", "cell": cell_key, "origin": Vector3(x0, 0.0, z0),
		"bufs": bufs, "placed": placed_list, "aabbs": aabbs, "boxes": cell_boxes})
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
		var origin: Vector3 = job["origin"]
		var bufs: Array = job["bufs"]
		var placed_list: Array = job["placed"]
		var aabbs: Array = job["aabbs"]

		if str(job["kind"]) == "ridge":
			ridge_in_flight.erase(cell_key)
			if not ridge_mode_active or absi(cell_key.x - last_ridge_cell.x) > ridge_ring_radius_cells or absi(cell_key.y - last_ridge_cell.y) > ridge_ring_radius_cells or ridge_active_cells.has(cell_key):
				continue
			var v_cnt: int = mtn_meshes.size() if not mtn_meshes.is_empty() else kurum_meshes.size()
			if v_cnt <= 0 or bufs.size() != v_cnt:
				continue
			var base_r: int = -1
			for s in range(0, ridge_pool_nodes.size(), v_cnt):
				var free_r := true
				for k in range(v_cnt):
					if ridge_pool_nodes[s + k].visible:
						free_r = false
						break
				if free_r:
					base_r = s
					break
			if base_r == -1:
				continue
			var bad_r := false
			for k in range(v_cnt):
				var pfa_r: PackedFloat32Array = bufs[k]
				if pfa_r.size() != ridge_pool_nodes[base_r + k].multimesh.instance_count * 12:
					bad_r = true
					break
			if bad_r:
				continue
			for k in range(v_cnt):
				var mmi_r := ridge_pool_nodes[base_r + k]
				mmi_r.position = origin
				mmi_r.multimesh.buffer = bufs[k]
				mmi_r.set_meta("cell_key", cell_key)
				if int(placed_list[k]) > 0:
					mmi_r.custom_aabb = aabbs[k]
					mmi_r.visible = true
				else:
					mmi_r.visible = false
			ridge_colliders_by_cell[cell_key] = job["boxes"]
			ridge_active_cells[cell_key] = true
			_update_nearby_rock_colliders(last_center_cell, last_ridge_cell)
			continue

		in_flight_cells.erase(cell_key)
		if absi(cell_key.x - last_center_cell.x) > ring_radius_cells or absi(cell_key.y - last_center_cell.y) > ring_radius_cells or active_cells.has(cell_key):
			continue
		var per_cell_slots: int = river_meshes.size() + kurum_meshes.size() + mtn_meshes.size()
		if per_cell_slots <= 0 or bufs.size() != per_cell_slots:
			continue
		var base_slot: int = -1
		for s in range(0, pool_nodes.size(), per_cell_slots):
			var group_free := true
			for k in range(per_cell_slots):
				if pool_nodes[s + k].visible:
					group_free = false
					break
			if group_free:
				base_slot = s
				break
		if base_slot == -1:
			continue
		var bad := false
		for k in range(per_cell_slots):
			var pfa: PackedFloat32Array = bufs[k]
			if pfa.size() != pool_nodes[base_slot + k].multimesh.instance_count * 12:
				bad = true
				break
		if bad:
			continue
		for k in range(per_cell_slots):
			var mmi := pool_nodes[base_slot + k]
			mmi.position = origin
			mmi.multimesh.buffer = bufs[k]
			mmi.set_meta("cell_key", cell_key)
			if int(placed_list[k]) > 0:
				mmi.custom_aabb = aabbs[k]
				mmi.visible = true
			else:
				mmi.visible = false
		rock_colliders_by_cell[cell_key] = job["boxes"]
		active_cells[cell_key] = true
		if absi(cell_key.x - last_col_cell.x) <= 1 and absi(cell_key.y - last_col_cell.y) <= 1:
			_update_nearby_rock_colliders(last_col_cell, last_ridge_cell)


func _update_nearby_rock_colliders(center_cell: Vector2i, ridge_center: Vector2i) -> void:
	if collider_pool.is_empty():
		return
	var pool_idx: int = 0
	var max_pool: int = collider_pool.size()
	if ridge_mode_active:
		for dx in range(-1, 2):
			for dz in range(-1, 2):
				var r_bucket: Array = ridge_colliders_by_cell.get(Vector2i(ridge_center.x + dx, ridge_center.y + dz), [])
				for item: Dictionary in r_bucket:
					if pool_idx >= max_pool:
						break
					var cs_r := collider_pool[pool_idx]
					var rot_r: Basis = item["rot"]
					var sz_r: Vector3 = item["size"]
					cs_r.transform = Transform3D(rot_r, item["pos"] + rot_r.y * (sz_r.y * 0.48))
					(cs_r.shape as BoxShape3D).size = sz_r
					cs_r.disabled = false
					pool_idx += 1
				if pool_idx >= max_pool:
					break
	for dx in range(-1, 2):
		for dz in range(-1, 2):
			var bucket: Array = rock_colliders_by_cell.get(Vector2i(center_cell.x + dx, center_cell.y + dz), [])
			for item: Dictionary in bucket:
				if pool_idx >= max_pool:
					break
				var cs := collider_pool[pool_idx]
				var rot_b: Basis = item["rot"]
				var sz: Vector3 = item["size"]
				cs.transform = Transform3D(rot_b, item["pos"] + rot_b.y * (sz.y * 0.48))
				(cs.shape as BoxShape3D).size = sz
				cs.disabled = false
				pool_idx += 1
			if pool_idx >= max_pool:
				break
	while pool_idx < max_pool:
		collider_pool[pool_idx].disabled = true
		pool_idx += 1
