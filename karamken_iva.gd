extends Node3D

@export var iva_pack_path: String = "res://models/karamken_iva_pack.glb"
@export var cell_size: float = 68.0
@export var ring_radius_cells: int = 4
@export var bushes_per_variant_in_cell: int = 12
@export_range(0.1, 1.0, 0.05) var density_multiplier: float = 0.86

var terrain_builder: Node3D
var terrain_mat: ShaderMaterial
var player_node: Node3D
var lakes_manager: Node3D
var iva_materials: Array[ShaderMaterial] = []

var variant_meshes: Array[Mesh] = []
var pool_nodes: Array[MultiMeshInstance3D] = []

var active_cells: Dictionary = {}
var pending_cells: Array[Vector2i] = []
var in_flight_cells: Dictionary = {}
var last_center_cell := Vector2i(99999, 99999)
var last_player_pos := Vector3(99999.0, 99999.0, 99999.0)
var last_winter_state: int = -1

var job_mutex := Mutex.new()
var completed_jobs: Array[Dictionary] = []
var shutting_down: bool = false

var riparian_noise: FastNoiseLite
var thicket_noise: FastNoiseLite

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

	_init_iva_streaming()

func _exit_tree() -> void:
	shutting_down = true

func _find_terrain_builder(root: Node) -> Node3D:
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("get_terrain_sample_info"):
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
func _process(_delta: float) -> void:
	if not terrain_builder or variant_meshes.is_empty():
		return
	if not player_node or not is_instance_valid(player_node):
		var root := get_tree().current_scene
		if root:
			player_node = _find_player(root)
	if not lakes_manager or not is_instance_valid(lakes_manager):
		var root := get_tree().current_scene
		if root:
			lakes_manager = _find_lakes_manager(root)

	_flush_completed_jobs(1)

	var p_pos := player_node.global_position if player_node else Vector3.ZERO
	var winter_on := false
	if terrain_mat:
		var w_param = terrain_mat.get_shader_parameter("is_winter")
		winter_on = bool(w_param) if w_param != null else false

	var w_int := 1 if winter_on else 0
	var moved := p_pos.distance_squared_to(last_player_pos) > 0.0009
	if moved or w_int != last_winter_state:
		last_player_pos = p_pos
		for smat in iva_materials:
			if smat:
				if moved:
					smat.set_shader_parameter("player_pos", p_pos)
				if w_int != last_winter_state:
					smat.set_shader_parameter("is_winter", winter_on)
		last_winter_state = w_int

	var c_cell := Vector2i(int(floorf(p_pos.x / cell_size)), int(floorf(p_pos.z / cell_size)))
	if c_cell != last_center_cell:
		last_center_cell = c_cell
		_schedule_ring_update(c_cell)
		_update_near_shadows(c_cell)

	if not pending_cells.is_empty() and in_flight_cells.size() < 2:
		_dispatch_cell(pending_cells.pop_front())

func _wrap_iva_material(orig_mat: Material, max_d: float) -> ShaderMaterial:
	var alb_tex: Texture2D = null
	if orig_mat is BaseMaterial3D:
		alb_tex = (orig_mat as BaseMaterial3D).albedo_texture

	var sh := Shader.new()
	sh.code = """
	shader_type spatial;
	render_mode cull_disabled, diffuse_lambert, specular_disabled;
	uniform sampler2D alb_tex : source_color, filter_nearest_mipmap, repeat_disable;
	uniform vec3 player_pos = vec3(0.0);
	uniform float max_dist = 300.0;
	uniform bool is_winter = false;
	varying vec3 v_world_n;
	varying float v_fade;

	void vertex() {
		vec3 wp = MODEL_MATRIX[3].xyz;
		v_world_n = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
		float cam_d = length(wp.xz - player_pos.xz);
		v_fade = 1.0 - smoothstep(max_dist * 0.78, max_dist, cam_d);
		VERTEX *= v_fade;

		if (cam_d < 30.0) {
			float h_mask = clamp(VERTEX.y * 0.62, 0.0, 1.4);
			float sway = sin(TIME * 1.30 + wp.x * 0.42 + wp.z * 0.42) * 0.028;
			VERTEX.x += sway * h_mask;
			VERTEX.z += sway * 0.55 * h_mask;
		}
	}

	void fragment() {
		if (v_fade <= 0.02) discard;
		vec4 col = texture(alb_tex, UV);
		vec3 final_col = col.rgb * 0.88;
		if (is_winter) {
			float is_leaf = smoothstep(0.03, 0.12, max(col.g, col.r) - col.b);
			vec3 bare_twig = vec3(0.29, 0.25, 0.20);
			float snow_top = smoothstep(0.22, 0.70, v_world_n.y);
			final_col = mix(final_col, bare_twig, is_leaf * 0.82);
			final_col = mix(final_col, vec3(0.84, 0.89, 0.96), snow_top * 0.86);
		}
		ALBEDO = final_col;
		ALPHA = col.a;
		ALPHA_SCISSOR_THRESHOLD = 0.50;
		ROUGHNESS = 0.95;
		SPECULAR = 0.0;
	}
	"""
	var smat := ShaderMaterial.new()
	smat.shader = sh
	smat.set_shader_parameter("max_dist", max_d)
	if alb_tex:
		smat.set_shader_parameter("alb_tex", alb_tex)
	iva_materials.append(smat)
	return smat
func _init_iva_streaming() -> void:
	for ch in get_children():
		remove_child(ch)
		ch.queue_free()

	iva_materials.clear()
	variant_meshes.clear()
	pool_nodes.clear()
	active_cells.clear()
	pending_cells.clear()
	in_flight_cells.clear()
	last_center_cell = Vector2i(99999, 99999)

	job_mutex.lock()
	completed_jobs.clear()
	job_mutex.unlock()

	if not ResourceLoader.exists(iva_pack_path):
		return

	var packed: PackedScene = load(iva_pack_path)
	if not packed:
		return

	var max_vis_d: float = float(ring_radius_cells) * cell_size + cell_size * 0.45
	var temp_root := packed.instantiate()
	var mat_cache := {}

	for node in temp_root.find_children("*", "MeshInstance3D", true, false):
		var mi := node as MeshInstance3D
		if not mi or not mi.mesh:
			continue
		var m_copy := mi.mesh.duplicate() as Mesh
		for s in range(m_copy.get_surface_count()):
			var orig_mat := m_copy.surface_get_material(s)
			if orig_mat:
				var key := orig_mat.get_rid().get_id()
				if not mat_cache.has(key):
					mat_cache[key] = _wrap_iva_material(orig_mat, max_vis_d)
				m_copy.surface_set_material(s, mat_cache[key])
		variant_meshes.append(m_copy)

	temp_root.queue_free()
	if variant_meshes.is_empty():
		return

	riparian_noise = FastNoiseLite.new()
	riparian_noise.seed = 31907
	riparian_noise.frequency = 0.0011

	thicket_noise = FastNoiseLite.new()
	thicket_noise.seed = 77431
	thicket_noise.frequency = 0.014

	var grid_dim: int = ring_radius_cells * 2 + 1
	var total_cells: int = grid_dim * grid_dim
	var v_count: int = variant_meshes.size()

	for idx in range(total_cells * v_count):
		var v_idx: int = idx % v_count
		var mm := MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.mesh = variant_meshes[v_idx]
		mm.instance_count = bushes_per_variant_in_cell

		var mmi := MultiMeshInstance3D.new()
		mmi.name = "IvaFast_%d" % idx
		mmi.multimesh = mm
		mmi.visibility_range_end = max_vis_d
		mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		mmi.visible = false
		add_child(mmi)
		pool_nodes.append(mmi)

	var start_pos := player_node.global_position if player_node else Vector3.ZERO
	last_center_cell = Vector2i(int(floorf(start_pos.x / cell_size)), int(floorf(start_pos.z / cell_size)))
	_schedule_ring_update(last_center_cell)
	for _init_step in range(9):
		if pending_cells.is_empty():
			break
		_dispatch_cell(pending_cells.pop_front())
func _update_near_shadows(center_cell: Vector2i) -> void:
	for mmi in pool_nodes:
		if mmi.visible:
			var c_key: Vector2i = mmi.get_meta("cell_key", Vector2i(99999, 99999))
			var near: bool = c_key.distance_squared_to(center_cell) <= 1
			mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if near else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF

func _schedule_ring_update(center_cell: Vector2i) -> void:
	if variant_meshes.is_empty():
		return
	var needed: Dictionary = {}
	for dx in range(-ring_radius_cells, ring_radius_cells + 1):
		for dz in range(-ring_radius_cells, ring_radius_cells + 1):
			needed[Vector2i(center_cell.x + dx, center_cell.y + dz)] = true

	for mmi in pool_nodes:
		if mmi.visible:
			var cell_key: Vector2i = mmi.get_meta("cell_key", Vector2i(99999, 99999))
			if not needed.has(cell_key):
				mmi.visible = false
				mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
				active_cells.erase(cell_key)

	var new_list: Array[Vector2i] = []
	for cell_key: Vector2i in needed.keys():
		if not active_cells.has(cell_key) and not in_flight_cells.has(cell_key):
			new_list.append(cell_key)
	new_list.sort_custom(func(a: Vector2i, b: Vector2i) -> bool:
		return a.distance_squared_to(center_cell) < b.distance_squared_to(center_cell)
	)
	pending_cells = new_list

func _dispatch_cell(cell_key: Vector2i) -> void:
	if active_cells.has(cell_key) or in_flight_cells.has(cell_key):
		return
	in_flight_cells[cell_key] = true
	var v_count: int = variant_meshes.size()
	WorkerThreadPool.add_task(func() -> void:
		_worker_build_cell(cell_key, v_count)
	)

func _worker_build_cell(cell_key: Vector2i, v_count: int) -> void:
	if shutting_down:
		return
	var x0: float = float(cell_key.x) * cell_size
	var z0: float = float(cell_key.y) * cell_size
	var bufs: Array[PackedFloat32Array] = []
	var counts: Array[int] = []
	var min_y: float = 99999.0
	var max_y: float = -99999.0
	for v_idx in range(v_count):
		var count: int = bushes_per_variant_in_cell
		var buf := PackedFloat32Array()
		buf.resize(count * 12)
		var rng := RandomNumberGenerator.new()
		rng.seed = (int(cell_key.x) * 68443) ^ (int(cell_key.y) * 21997) ^ (v_idx * 59123)
		var placed: int = 0
		for j in range(count):
			var off: int = j * 12
			var wx: float = x0 + rng.randf_range(0.0, cell_size)
			var wz: float = z0 + rng.randf_range(0.0, cell_size)
			var valid: bool = true
			var near_shore: bool = false
			if lakes_manager:
				if bool(lakes_manager.call("is_point_in_lake", wx, wz, 3.0)):
					valid = false
				elif bool(lakes_manager.call("is_point_in_lake", wx, wz, 14.0)):
					near_shore = true
			var h0: float = 0.0
			var slope_vec := Vector3.UP
			if valid:
				var info: Dictionary = terrain_builder.call("get_terrain_sample_info", wx, wz)
				h0 = info["y"]
				var slope: float = info["slope"]
				var valley: float = info["valley"]
				var rock_f: float = info["rock"]
				slope_vec = info["normal"]
				if h0 <= -500.0 or h0 > 190.0 or slope > 0.26 or rock_f >= 0.65 or (valley < 0.36 and not near_shore):
					valid = false
				else:
					var soil_fit: float = 1.0 - smoothstep(0.28, 0.65, rock_f)
					var rip_zone: float = smoothstep(-0.24, 0.28, riparian_noise.get_noise_2d(wx, wz))
					var thicket: float = smoothstep(-0.22, 0.44, thicket_noise.get_noise_2d(wx, wz))
					var shore_boost: float = 1.35 if near_shore else 1.0
					var prob: float = clampf(soil_fit * (0.34 + thicket * 0.74) * (0.48 + valley * 0.62) * (0.55 + rip_zone * 0.55) * shore_boost * density_multiplier, 0.0, 0.96)
					if rng.randf() > prob:
						valid = false
			if not valid:
				for k in range(11):
					buf[off + k] = 0.0
				buf[off + 7] = -5000.0
				continue
			var sc: float = rng.randf_range(0.82, 1.38)
			var sy: float = sc * rng.randf_range(0.88, 1.16)
			var rot_b := Basis().rotated(Vector3.UP, rng.randf_range(0.0, TAU))
			rot_b = rot_b.slerp(Basis(Quaternion(Vector3.UP, slope_vec)) * rot_b, 0.45)
			var b := rot_b.scaled(Vector3(sc, sy, sc))
			var wy: float = h0 - 0.06
			min_y = minf(min_y, wy - 0.4)
			max_y = maxf(max_y, wy + 5.5)
			buf[off + 0] = b.x.x; buf[off + 1] = b.y.x; buf[off + 2] = b.z.x; buf[off + 3] = wx
			buf[off + 4] = b.x.y; buf[off + 5] = b.y.y; buf[off + 6] = b.z.y; buf[off + 7] = wy
			buf[off + 8] = b.x.z; buf[off + 9] = b.y.z; buf[off + 10] = b.z.z; buf[off + 11] = wz
			placed += 1
		bufs.append(buf)
		counts.append(placed)
	job_mutex.lock()
	completed_jobs.append({"cell": cell_key, "bufs": bufs, "counts": counts, "aabb": AABB(Vector3(x0 - 3.5, min_y, z0 - 3.5), Vector3(cell_size + 7.0, maxf(5.0, max_y - min_y), cell_size + 7.0))})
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
		var v_count: int = variant_meshes.size()
		var slots: Array[int] = []
		for v_idx in range(v_count):
			var found: int = -1
			for idx in range(v_idx, pool_nodes.size(), v_count):
				if not pool_nodes[idx].visible:
					found = idx
					break
			if found == -1:
				slots.clear()
				break
			slots.append(found)
		if slots.is_empty():
			continue
		var is_near: bool = cell_key.distance_squared_to(last_center_cell) <= 1
		var bufs: Array = job["bufs"]
		var counts: Array = job["counts"]
		for v_idx in range(slots.size()):
			var mmi := pool_nodes[slots[v_idx]]
			mmi.multimesh.buffer = bufs[v_idx]
			mmi.set_meta("cell_key", cell_key)
			if int(counts[v_idx]) > 0:
				mmi.custom_aabb = job["aabb"]
				mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if is_near else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
				mmi.visible = true
			else:
				mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
				mmi.visible = false
		active_cells[cell_key] = true
