@tool
extends Node3D

@export var build_terrain_now: bool = false:
	set(val):
		build_terrain_now = false
		if val and not Engine.is_editor_hint():
			_rebuild_all()

@export var force_settings: bool = true
@export var map_size_meters: float = 61440.0
@export var height_scale_m: float = 1480.0
@export_range(0.0, 60.0, 1.0) var channel_depth_m: float = 22.0
@export_range(0.0, 30.0, 0.5) var rill_depth_m: float = 7.0
@export_range(8.0, 120.0, 2.0) var rill_spacing_m: float = 26.0
@export_range(0.0, 4.0, 0.1) var micro_relief_m: float = 1.2

@export var far_forest_enabled: bool = true
@export_range(0.5, 8.0, 0.1) var far_forest_km: float = 5.0
@export_range(0.2, 3.0, 0.05) var far_wall_multiplier: float = 0.6
@export var far_attempts: int = 900000
@export_range(0.0, 1.0, 0.02) var far_base_density: float = 0.06
@export_range(0.02, 0.60, 0.02) var far_veg_min: float = 0.18
@export_range(4.0, 20.0, 0.5) var far_tree_height: float = 12.0
@export_range(1.0, 6.0, 0.1) var far_stlanik_height: float = 3.0
@export_range(0.5, 2.0, 0.05) var far_width_scale: float = 1.0
@export_range(0.8, 3.0, 0.05) var far_spacing_near: float = 1.25
@export_range(0.8, 4.0, 0.05) var far_spacing_mid: float = 1.60
@export_range(0.8, 5.0, 0.05) var far_spacing_far: float = 2.20
@export_range(0.05, 3.0, 0.05) var detail_fade_begin_m: float = 0.35
@export_range(1.0, 24.0, 0.5) var detail_fade_end_m: float = 9.0
@export_range(0.0, 4.0, 0.1) var bump_strength: float = 1.5
@export_range(0.0, 1.0, 0.05) var mottle_depth: float = 0.30

const HEIGHTMAP_PATH := "res://Heightmap/60_332_151_244_11_2048_2048_16bit.png"
const FAST_SAT_PATH := "res://terrain_data/karamken_hd_sat.jpg"
const FALLBACK_SAT_PATH := "res://terrain_data/karamken_4k_sat.jpg"
const DUFF_TEX_PATH := "res://terrain_data/ground_duff.png"
const GRAVEL_TEX_PATH := "res://terrain_data/ground_gravel.png"
const SHARDS_TEX_PATH := "res://terrain_data/rock_shards.png"
const ROCK_ATLAS_PATH := "res://models/karamken_rocks_pack_Mountain_Atlas.png"
const CLIFF_TEX_PATH := "res://models/korona_peak_korona_cliff_1.png"
const LARCH_IMP_A := "res://larch_tree.png"
const LARCH_IMP_B := "res://larch_tree1.png"

const TRAIL_PX := 256
const TRAIL_M := 128.0
const MACRO_TILE_M := 112.0
const MICRO_TILE_M := 9.0
const INFO_HALF := 3072.0
const INFO_STEP := 48.0
const INFO_DIM := 128
const INFO_TOTAL := 16384
const INFO_FLOATS := 98304
const BAKE_BUDGET_US := 4000
const ROAD_HALF := 6144.0
const ROAD_STEP := 24.0
const ROAD_DIM := 512
const ROAD_TOTAL := 262144
const FADE_SEC := 0.5
const LEAD_METERS := 92.0
const WALK_CONC := 2
const BURST_CONC := 6
const BURST_LEN := 2.5
const TELEPORT_DIST := 55.0
const FAR_REBUILD_DIST := 900.0
const IMP_ASPECT_TREE := 0.44
const IMP_ASPECT_BUSH := 1.5
const IMP_SCAN_SIDE := 256
const IMP_ALPHA_CUT := 0.35
const IMP_WHITE_CUT := 0.88

const LOD_N := 96
const LOD_CELLS := [4.0, 16.0, 64.0, 256.0, 640.0]
const FLOW_DIM := 512
const COL_N := 129
const COL_CELL := 4.0

var dem_vals := PackedFloat32Array()
var dem_w: int = 0
var dem_h: int = 0
var flow_vals := PackedFloat32Array()
var terrain_ready: bool = false

var lod_nodes: Array[MeshInstance3D] = []
var lod_centers: Array[Vector2] = []
var terrain_root: Node3D
var terrain_mat: ShaderMaterial
var col_body: StaticBody3D
var col_shape: HeightMapShape3D
var col_node: CollisionShape3D
var col_center := Vector2(1e9, 1e9)
var col_offset := Vector3(1e9, 1e9, 1e9)
var col_dbg: int = 0

var cached_sat_tex: Texture2D
var sat_bytes := PackedByteArray()
var sat_w: int = 0
var sat_h: int = 0
var macro_tex: ImageTexture
var micro_tex: ImageTexture
var rock_atlas_tex: Texture2D
var cliff_tex: Texture2D

var snow_patch: MeshInstance3D
var snow_patch_mat: ShaderMaterial
var snow_h_tex: ImageTexture
var snow_h_img: Image
var snow_center := Vector2(1e9, 1e9)
var tracked_player: Node3D
var paths_manager: Node3D
var lakes_manager: Node3D
var terrain_offset := Vector3.ZERO

var info_cache := PackedFloat32Array()
var info_road := PackedByteArray()
var info_ready: bool = false
var info_building: bool = false
var info_built_seg: int = -1
var veg_bytes := PackedByteArray()
var veg_w: int = 0
var veg_h: int = 0
var road_mask := PackedByteArray()

var trail_img: Image
var trail_tex: ImageTexture
var trail_origin := Vector2.ZERO
var _last_trail_pos := Vector3(99999.0, 99999.0, 99999.0)

var stream_managers: Array[Dictionary] = []
var stream_fades: Array[Dictionary] = []
var stream_prev := Vector3.ZERO
var stream_vel := Vector2.ZERO
var stream_now: float = 0.0
var stream_burst_until: float = 0.0
var stream_scan_cd: float = 0.0
var stream_on: bool = false

var far_trees_mmi: MultiMeshInstance3D
var far_stlanik_mmi: MultiMeshInstance3D
var far_trees_mat: ShaderMaterial
var far_stlanik_mat: ShaderMaterial
var far_center := Vector3(99999.0, 0.0, 99999.0)
var far_building: bool = false
var far_mutex := Mutex.new()
var far_done: Array[Dictionary] = []
var far_ready: bool = false
var far_bounds: float = 9000.0
var far_tree_cap: int = 0
var far_stlanik_cap: int = 0
var imp_info_a: Dictionary = {}
var imp_info_b: Dictionary = {}
var imp_aspect_avg: float = IMP_ASPECT_TREE

var rill_noise: FastNoiseLite
var micro_noise: FastNoiseLite

func _apply_forced() -> void:
	if not force_settings:
		return
	map_size_meters = 61440.0
	height_scale_m = 1480.0
	channel_depth_m = 22.0
	rill_depth_m = 7.0
	rill_spacing_m = 26.0
	micro_relief_m = 1.2
	far_wall_multiplier = 0.6
	far_base_density = 0.06
	far_veg_min = 0.18
	far_width_scale = 1.0
	detail_fade_begin_m = 0.35
	detail_fade_end_m = 9.0
	bump_strength = 1.5
	mottle_depth = 0.30

func _ready() -> void:
	if Engine.is_editor_hint():
		return
	var root := get_tree().current_scene
	if root == null:
		return
	position = Vector3.ZERO
	_apply_forced()
	for cam: Camera3D in root.find_children("*", "Camera3D", true, false):
		cam.far = 45000.0
	for old_name in ["MeshInstance3D", "Terrain3D"]:
		var old_n := root.get_node_or_null(old_name)
		if old_n and old_n is Node3D:
			old_n.visible = false
	var old_field := root.find_child("GrassField", true, false)
	if old_field:
		if old_field is MultiMeshInstance3D:
			old_field.multimesh = null
		old_field.set_process(false)
		if old_field is Node3D:
			(old_field as Node3D).visible = false
	_rebuild_all()
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("is_point_on_path"):
			paths_manager = n as Node3D
			break
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("is_point_in_lake"):
			lakes_manager = n as Node3D
			break
	_build_far_forest_nodes()
	_watch_and_bake()

func _exit_tree() -> void:
	far_building = false

func _rebuild_all() -> void:
	_apply_forced()
	_load_dem()
	_bake_flow()
	_bake_detail_textures()
	_load_sat()
	_build_terrain_material()
	_build_lod_nodes()
	_build_collision()
	_align_spawn()
	_build_snow_patch()
	terrain_ready = true
	info_built_seg = -1
	far_ready = false
	print("=== МИР: LOD 4/16/64/256/640 | коллизия по центру игрока ===")

# ================= ВЫСОТЫ =================

func _load_dem() -> void:
	var t: Texture2D = load(HEIGHTMAP_PATH)
	if t == null:
		push_error("НЕТ КАРТЫ ВЫСОТ: " + HEIGHTMAP_PATH)
		return
	var img := t.get_image()
	if img.is_compressed():
		img.decompress()
	dem_w = img.get_width()
	dem_h = img.get_height()
	dem_vals.resize(dem_w * dem_h)
	for y in range(dem_h):
		for x in range(dem_w):
			dem_vals[y * dem_w + x] = img.get_pixel(x, y).r
	rill_noise = FastNoiseLite.new()
	rill_noise.seed = 913471
	rill_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	rill_noise.fractal_type = FastNoiseLite.FRACTAL_FBM
	rill_noise.fractal_octaves = 3
	rill_noise.frequency = 1.0
	micro_noise = FastNoiseLite.new()
	micro_noise.seed = 55219
	micro_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	micro_noise.fractal_octaves = 3
	micro_noise.frequency = 1.0 / 11.0
	print("=== КАРТА: %dx%d загружена ===" % [dem_w, dem_h])

func _dem_bilinear(u: float, v: float) -> float:
	if dem_w < 2 or dem_h < 2:
		return 0.0
	var fx: float = clampf(u, 0.0, 1.0) * float(dem_w - 1)
	var fy: float = clampf(v, 0.0, 1.0) * float(dem_h - 1)
	var x0: int = int(fx)
	var y0: int = int(fy)
	var x1: int = mini(x0 + 1, dem_w - 1)
	var y1: int = mini(y0 + 1, dem_h - 1)
	var tx: float = fx - float(x0)
	var ty: float = fy - float(y0)
	var r0: int = y0 * dem_w
	var r1: int = y1 * dem_w
	return lerpf(lerpf(dem_vals[r0 + x0], dem_vals[r0 + x1], tx), lerpf(dem_vals[r1 + x0], dem_vals[r1 + x1], tx), ty)

func _base_h(lx: float, lz: float) -> float:
	var half: float = map_size_meters * 0.5
	return _dem_bilinear((lx + half) / map_size_meters, (lz + half) / map_size_meters) * height_scale_m

func _bake_flow() -> void:
	if dem_w < 2:
		return
	var t0: int = Time.get_ticks_usec()
	var n: int = FLOW_DIM * FLOW_DIM
	var hs := PackedFloat32Array()
	hs.resize(n)
	var hmin: float = 1e9
	var hmax: float = -1e9
	for z in range(FLOW_DIM):
		var v: float = float(z) / float(FLOW_DIM - 1)
		for x in range(FLOW_DIM):
			var h: float = _dem_bilinear(float(x) / float(FLOW_DIM - 1), v) * height_scale_m
			hs[z * FLOW_DIM + x] = h
			hmin = minf(hmin, h)
			hmax = maxf(hmax, h)
	var span: float = maxf(0.001, hmax - hmin)
	const BK := 2048
	var counts := PackedInt32Array()
	counts.resize(BK)
	var bof := PackedInt32Array()
	bof.resize(n)
	for i in range(n):
		var b: int = clampi(int((hs[i] - hmin) / span * float(BK - 1)), 0, BK - 1)
		bof[i] = b
		counts[b] += 1
	var cursor := PackedInt32Array()
	cursor.resize(BK)
	var run: int = 0
	for b in range(BK):
		cursor[b] = run
		run += counts[b]
	var order := PackedInt32Array()
	order.resize(n)
	for i in range(n):
		var b2: int = bof[i]
		order[cursor[b2]] = i
		cursor[b2] += 1
	var down := PackedInt32Array()
	down.resize(n)
	var cell_m: float = map_size_meters / float(FLOW_DIM - 1)
	for z in range(FLOW_DIM):
		for x in range(FLOW_DIM):
			var i2: int = z * FLOW_DIM + x
			down[i2] = -1
			if x == 0 or z == 0 or x == FLOW_DIM - 1 or z == FLOW_DIM - 1:
				continue
			var best: int = -1
			var bd: float = 0.0
			for dz in range(-1, 2):
				for dx in range(-1, 2):
					if dx == 0 and dz == 0:
						continue
					var j: int = (z + dz) * FLOW_DIM + (x + dx)
					var d: float = cell_m * sqrt(float(dx * dx + dz * dz))
					var drop: float = (hs[i2] - hs[j]) / d
					if drop > bd:
						bd = drop
						best = j
			down[i2] = best
	var acc := PackedFloat32Array()
	acc.resize(n)
	for i3 in range(n):
		acc[i3] = 1.0
	for k in range(n - 1, -1, -1):
		var i4: int = order[k]
		var d2: int = down[i4]
		if d2 >= 0:
			acc[d2] += acc[i4]
	var mx: float = 1.0
	for a in acc:
		mx = maxf(mx, a)
	var lm: float = log(mx)
	flow_vals.resize(n)
	for i5 in range(n):
		flow_vals[i5] = log(maxf(1.0, acc[i5])) / lm
	print("=== СТОК: %d ячеек за %.1f с ===" % [n, float(Time.get_ticks_usec() - t0) / 1000000.0])

func _flow_at(lx: float, lz: float) -> float:
	if flow_vals.size() != FLOW_DIM * FLOW_DIM:
		return 0.0
	var half: float = map_size_meters * 0.5
	var fx: float = clampf((lx + half) / map_size_meters, 0.0, 1.0) * float(FLOW_DIM - 1)
	var fy: float = clampf((lz + half) / map_size_meters, 0.0, 1.0) * float(FLOW_DIM - 1)
	var x0: int = int(fx)
	var y0: int = int(fy)
	var x1: int = mini(x0 + 1, FLOW_DIM - 1)
	var y1: int = mini(y0 + 1, FLOW_DIM - 1)
	var tx: float = fx - float(x0)
	var ty: float = fy - float(y0)
	var r0: int = y0 * FLOW_DIM
	var r1: int = y1 * FLOW_DIM
	return lerpf(lerpf(flow_vals[r0 + x0], flow_vals[r0 + x1], tx), lerpf(flow_vals[r1 + x0], flow_vals[r1 + x1], tx), ty)

func _terrain_h(lx: float, lz: float) -> float:
	var b: float = _base_h(lx, lz)
	var e: float = 40.0
	var gx: float = (_base_h(lx + e, lz) - _base_h(lx - e, lz)) / (2.0 * e)
	var gz: float = (_base_h(lx, lz + e) - _base_h(lx, lz - e)) / (2.0 * e)
	var g: float = sqrt(gx * gx + gz * gz)
	var st: float = smoothstep(0.05, 0.30, g)
	var h: float = b
	if st > 0.001 and g > 0.0001:
		var dx: float = -gx / g
		var dz: float = -gz / g
		var u: float = (lx * dx + lz * dz) / (rill_spacing_m * 8.0)
		var v: float = (lx * -dz + lz * dx) / rill_spacing_m
		var groove: float = pow(maxf(0.0, 1.0 - absf(rill_noise.get_noise_2d(u, v)) * 2.1), 2.0)
		var chan: float = smoothstep(0.52, 0.90, _flow_at(lx, lz))
		h -= (groove * rill_depth_m + chan * channel_depth_m) * st
	h += micro_noise.get_noise_2d(lx, lz) * micro_relief_m * (0.35 + 0.65 * st)
	var half: float = map_size_meters * 0.5
	h -= smoothstep(0.94, 1.0, maxf(absf(lx), absf(lz)) / half) * 950.0
	return h

func _sample_surface_y(wx: float, wz: float) -> float:
	if dem_vals.is_empty():
		return 0.0
	return _terrain_h(wx, wz)

func get_terrain_sample_info(world_x: float, world_z: float) -> Dictionary:
	var lx: float = world_x - terrain_offset.x
	var lz: float = world_z - terrain_offset.z
	var half: float = map_size_meters * 0.5
	if dem_vals.is_empty() or maxf(absf(lx), absf(lz)) > half * 0.93:
		return {"y": -999.0, "slope": 1.0, "valley": 0.0, "rock": 1.0, "normal": Vector3.UP, "is_road": false}
	var h0: float = _terrain_h(lx, lz) + terrain_offset.y
	if info_ready and absf(world_x) < INFO_HALF and absf(world_z) < INFO_HALF:
		if info_cache.size() == INFO_FLOATS and info_road.size() == INFO_TOTAL:
			var gx: int = clampi(int((world_x + INFO_HALF) / INFO_STEP), 0, INFO_DIM - 1)
			var gz: int = clampi(int((world_z + INFO_HALF) / INFO_STEP), 0, INFO_DIM - 1)
			var cell: int = gz * INFO_DIM + gx
			var bi: int = cell * 6
			if info_road[cell] != 0:
				return {"y": -999.0, "slope": 1.0, "valley": 0.0, "rock": 1.0, "normal": Vector3.UP, "is_road": true}
			return {"y": h0, "slope": info_cache[bi], "valley": info_cache[bi + 1], "rock": info_cache[bi + 2],
				"normal": Vector3(info_cache[bi + 3], info_cache[bi + 4], info_cache[bi + 5]), "is_road": false}
	var e: float = 4.0
	var hx: float = _terrain_h(lx + e, lz) + terrain_offset.y
	var hz: float = _terrain_h(lx, lz + e) + terrain_offset.y
	var nrm: Vector3 = Vector3(h0 - hx, e, h0 - hz).normalized()
	var sl: float = 1.0 - clampf(nrm.y, 0.0, 1.0)
	return {"y": h0, "slope": sl, "valley": 0.0, "rock": smoothstep(0.20, 0.44, sl), "normal": nrm, "is_road": false}

# ================= LOD =================

func _build_lod_nodes() -> void:
	if terrain_root and is_instance_valid(terrain_root):
		terrain_root.queue_free()
	terrain_root = Node3D.new()
	terrain_root.name = "SeamlessTerrain"
	add_child(terrain_root)
	lod_nodes.clear()
	lod_centers.clear()
	for i in range(LOD_CELLS.size()):
		var mi := MeshInstance3D.new()
		mi.name = "LOD_%d" % i
		mi.material_override = terrain_mat
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		mi.custom_aabb = AABB(Vector3(-40000, -3000, -40000), Vector3(80000, 6000, 80000))
		terrain_root.add_child(mi)
		lod_nodes.append(mi)
		lod_centers.append(Vector2(1e9, 1e9))
	_update_lod(Vector3.ZERO, true)

func _lod_cell(i: int) -> float:
	return float(LOD_CELLS[i])

func _update_lod(p: Vector3, force: bool) -> void:
	var lx: float = p.x - terrain_offset.x
	var lz: float = p.z - terrain_offset.z
	for i in range(lod_nodes.size()):
		var cell: float = _lod_cell(i)
		var snap: float = cell * 2.0
		var cx: float = 0.0
		var cz: float = 0.0
		if i < lod_nodes.size() - 1:
			cx = roundf(lx / snap) * snap
			cz = roundf(lz / snap) * snap
		if not force and lod_centers[i] == Vector2(cx, cz):
			continue
		lod_centers[i] = Vector2(cx, cz)
		_build_ring(i, cx, cz)

func _build_ring(idx: int, cx: float, cz: float) -> void:
	var cell: float = _lod_cell(idx)
	var n: int = LOD_N
	var half_ext: float = cell * float(n) * 0.5
	var hole_half: float = 0.0
	if idx > 0:
		var ic: float = _lod_cell(idx - 1)
		# ДЫРКА МЕНЬШЕ ВНУТРЕННЕГО КОЛЬЦА НА 4 ЯЧЕЙКИ: ГАРАНТИРОВАННОЕ ПЕРЕКРЫТИЕ
		hole_half = maxf(0.0, ic * float(n) * 0.5 - ic * 4.0)
	var gw: int = n + 1
	var verts := PackedVector3Array()
	var norms := PackedVector3Array()
	var uvs := PackedVector2Array()
	var inds := PackedInt32Array()
	verts.resize(gw * gw)
	norms.resize(gw * gw)
	uvs.resize(gw * gw)
	var half: float = map_size_meters * 0.5
	var e: float = maxf(cell * 0.5, 2.0)
	for z in range(gw):
		for x in range(gw):
			var wx: float = cx - half_ext + float(x) * cell
			var wz: float = cz - half_ext + float(z) * cell
			var h: float = _terrain_h(wx, wz)
			var i: int = z * gw + x
			verts[i] = Vector3(wx, h, wz)
			norms[i] = Vector3(h - _terrain_h(wx + e, wz), e, h - _terrain_h(wx, wz + e)).normalized()
			uvs[i] = Vector2((wx + half) / map_size_meters, (wz + half) / map_size_meters)
	var slo: int = -1
	var shi: int = -1
	if hole_half > 0.0:
		var hc: int = int(roundf(hole_half / cell))
		slo = n / 2 - hc
		shi = n / 2 + hc
	for z in range(n):
		for x in range(n):
			if slo >= 0 and x >= slo and x < shi and z >= slo and z < shi:
				continue
			var i0: int = z * gw + x
			var i1: int = i0 + 1
			var i2: int = i0 + gw
			var i3: int = i2 + 1
			inds.append(i0); inds.append(i1); inds.append(i2)
			inds.append(i1); inds.append(i3); inds.append(i2)
	var skirt: float = cell * 2.0
	var edges: Array = []
	for x in range(n):
		edges.append([x, x + 1])
	for x in range(n):
		edges.append([n * gw + x + 1, n * gw + x])
	for z in range(n):
		edges.append([(z + 1) * gw, z * gw])
	for z in range(n):
		edges.append([z * gw + n, (z + 1) * gw + n])
	for ed in edges:
		var a: int = int(ed[0])
		var b: int = int(ed[1])
		var va: Vector3 = verts[a]
		var vb: Vector3 = verts[b]
		var bi2: int = verts.size()
		verts.append(Vector3(va.x, va.y - skirt, va.z))
		verts.append(Vector3(vb.x, vb.y - skirt, vb.z))
		norms.append(norms[a]); norms.append(norms[a])
		uvs.append(uvs[a]); uvs.append(uvs[b])
		inds.append(a); inds.append(b); inds.append(bi2)
		inds.append(b); inds.append(bi2 + 1); inds.append(bi2)
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = norms
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	arrays[Mesh.ARRAY_INDEX] = inds
	var am := ArrayMesh.new()
	am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	lod_nodes[idx].mesh = am
	lod_nodes[idx].position = Vector3.ZERO

# ================= КОЛЛИЗИЯ =================
# HeightMapShape3D УЖЕ ЦЕНТРИРОВАН В НУЛЕ. НИКАКИХ СДВИГОВ НА ПОЛОВИНУ РАЗМЕРА.

func _build_collision() -> void:
	if col_body and is_instance_valid(col_body):
		col_body.queue_free()
	col_body = StaticBody3D.new()
	col_body.name = "TerrainCollision"
	col_body.collision_layer = 1
	col_body.collision_mask = 1
	col_node = CollisionShape3D.new()
	col_shape = HeightMapShape3D.new()
	col_shape.map_width = COL_N
	col_shape.map_depth = COL_N
	var init := PackedFloat32Array()
	init.resize(COL_N * COL_N)
	col_shape.map_data = init
	col_node.shape = col_shape
	col_node.scale = Vector3(COL_CELL, 1.0, COL_CELL)
	col_body.add_child(col_node)
	add_child(col_body)
	col_center = Vector2(1e9, 1e9)
	col_offset = Vector3(1e9, 1e9, 1e9)

func _update_collision(p: Vector3) -> void:
	if col_shape == null:
		return
	var lx: float = p.x - terrain_offset.x
	var lz: float = p.z - terrain_offset.z
	var snap: float = 16.0
	var cx: float = roundf(lx / snap) * snap
	var cz: float = roundf(lz / snap) * snap
	if col_center == Vector2(cx, cz) and col_offset == terrain_offset:
		return
	col_center = Vector2(cx, cz)
	col_offset = terrain_offset
	var data := PackedFloat32Array()
	data.resize(COL_N * COL_N)
	var off: float = COL_CELL * float(COL_N - 1) * 0.5
	for z in range(COL_N):
		for x in range(COL_N):
			data[z * COL_N + x] = _terrain_h(cx - off + float(x) * COL_CELL, cz - off + float(z) * COL_CELL)
	col_shape.map_data = data
	col_body.position = Vector3(cx + terrain_offset.x, terrain_offset.y, cz + terrain_offset.z)
	if col_dbg < 3:
		col_dbg += 1
		var under: float = _terrain_h(lx, lz) + terrain_offset.y
		print("=== КОЛЛИЗИЯ: центр (%.0f, %.0f) | покрытие +-%.0f м | земля под игроком %.1f ===" % [
			col_body.position.x, col_body.position.z, off, under])

# СТРАХОВКА: ЕСЛИ ПРОВалился БОЛЕЕ ЧЕМ НА 6 М — ВЕРНУТЬ НА ПОВЕРХНОСТЬ
func _guard_player(p: Vector3) -> void:
	var lx: float = p.x - terrain_offset.x
	var lz: float = p.z - terrain_offset.z
	var surf: float = _terrain_h(lx, lz) + terrain_offset.y
	if p.y < surf - 6.0:
		tracked_player.global_position = Vector3(p.x, surf + 1.6, p.z)
		if tracked_player is CharacterBody3D:
			(tracked_player as CharacterBody3D).velocity = Vector3.ZERO
		col_center = Vector2(1e9, 1e9)
		_update_collision(tracked_player.global_position)

func _align_spawn() -> void:
	var root := get_tree().current_scene
	if root == null:
		return
	var half: float = map_size_meters * 0.5
	var scan: float = half * 0.6
	var st: float = scan / 20.0
	var min_h: float = 1e9
	var best := Vector2.ZERO
	var g: float = -scan
	while g <= scan:
		var g2: float = -scan
		while g2 <= scan:
			var h: float = _terrain_h(g, g2)
			if h < min_h:
				min_h = h
				best = Vector2(g, g2)
			g2 += st
		g += st
	terrain_offset = Vector3(-best.x, -min_h, -best.y)
	if terrain_root:
		terrain_root.position = terrain_offset
	tracked_player = _find_player_node(root)
	if tracked_player:
		var y: float = _terrain_h(best.x, best.y) + terrain_offset.y
		tracked_player.global_position = Vector3(0.0, y + 1.6, 0.0)
		if tracked_player is CharacterBody3D:
			(tracked_player as CharacterBody3D).velocity = Vector3.ZERO
			(tracked_player as CharacterBody3D).floor_max_angle = deg_to_rad(95.0)
	col_center = Vector2(1e9, 1e9)
	col_offset = Vector3(1e9, 1e9, 1e9)
	_update_lod(Vector3.ZERO, true)
	_update_collision(Vector3.ZERO)

func _find_player_node(root: Node) -> Node3D:
	for c: String in ["player", "Player"]:
		var n := root.get_node_or_null(c)
		if n and n is Node3D:
			return n as Node3D
	for ch in root.find_children("*", "CharacterBody3D", true, false):
		if ch is Node3D:
			return ch as Node3D
	return null

# ================= ТЕКСТУРЫ =================

func _hash_lat(ix: int, iy: int, sd: int) -> float:
	var h: int = (ix * 73856093) ^ (iy * 19349663) ^ (sd * 83492791)
	h = h & 0xFFFFFF
	h = (h * 1103515245 + 12345) & 0x7FFFFFFF
	return float(h % 65536) / 65536.0

func _bake_organic(size: int, base_cells: int, octaves: int, sd: int) -> PackedFloat32Array:
	var out := PackedFloat32Array()
	out.resize(size * size)
	var lats: Array = []
	var pers: Array = []
	var amps: Array = []
	var amp: float = 1.0
	var total: float = 0.0
	var p: int = maxi(2, base_cells)
	for o in range(octaves):
		var lat := PackedFloat32Array()
		lat.resize(p * p)
		for iy in range(p):
			for ix in range(p):
				lat[iy * p + ix] = _hash_lat(ix, iy, sd + o * 977)
		lats.append(lat); pers.append(p); amps.append(amp)
		total += amp
		amp *= 0.5
		p *= 2
	var inv: float = 1.0 / float(size)
	for z in range(size):
		var py: float = float(z) * inv
		for x in range(size):
			var px: float = float(x) * inv
			var v: float = 0.0
			for o in range(octaves):
				var per: int = pers[o]
				var lat: PackedFloat32Array = lats[o]
				var fx: float = px * float(per)
				var fy: float = py * float(per)
				var x0: int = int(fx)
				var y0: int = int(fy)
				var tx: float = fx - float(x0)
				var ty: float = fy - float(y0)
				var sx: float = tx * tx * (3.0 - 2.0 * tx)
				var sy: float = ty * ty * (3.0 - 2.0 * ty)
				var xa: int = x0 % per
				var ya: int = y0 % per
				var xb: int = (xa + 1) % per
				var yb: int = (ya + 1) % per
				var r0: int = ya * per
				var r1: int = yb * per
				v += lerpf(lerpf(lat[r0 + xa], lat[r0 + xb], sx), lerpf(lat[r1 + xa], lat[r1 + xb], sx), sy) * float(amps[o])
			out[z * size + x] = clampf(v / total, 0.0, 1.0)
	return out

func _bake_detail_textures() -> void:
	if macro_tex and micro_tex:
		return
	var ms: int = 128
	var m0 := _bake_organic(ms, 4, 4, 101)
	var m1 := _bake_organic(ms, 4, 4, 202)
	var m2 := _bake_organic(ms, 4, 4, 303)
	var m3 := _bake_organic(ms, 4, 4, 404)
	var mimg := Image.create(ms, ms, true, Image.FORMAT_RGBA8)
	for z in range(ms):
		for x in range(ms):
			var i: int = z * ms + x
			mimg.set_pixel(x, z, Color(m0[i], m1[i], m2[i], m3[i]))
	mimg.generate_mipmaps()
	macro_tex = ImageTexture.create_from_image(mimg)
	var us: int = 256
	var u0 := _bake_organic(us, 16, 4, 505)
	var u1 := _bake_organic(us, 16, 4, 606)
	var u2 := _bake_organic(us, 16, 4, 707)
	var u3 := _bake_organic(us, 16, 4, 808)
	var uimg := Image.create(us, us, true, Image.FORMAT_RGBA8)
	for z in range(us):
		for x in range(us):
			var i2: int = z * us + x
			uimg.set_pixel(x, z, Color(u0[i2], u1[i2], u2[i2], u3[i2]))
	uimg.generate_mipmaps()
	micro_tex = ImageTexture.create_from_image(uimg)

func _load_sat() -> void:
	var path: String = FAST_SAT_PATH if ResourceLoader.exists(FAST_SAT_PATH) else FALLBACK_SAT_PATH
	if not ResourceLoader.exists(path):
		return
	var t: Texture2D = load(path)
	if t == null:
		return
	var img := t.get_image()
	if img.is_compressed():
		img.decompress()
	img.resize(2048, 2048, Image.INTERPOLATE_LANCZOS)
	img.convert(Image.FORMAT_RGBA8)
	sat_bytes = img.get_data()
	sat_w = img.get_width()
	sat_h = img.get_height()
	img.generate_mipmaps()
	cached_sat_tex = ImageTexture.create_from_image(img)
	if ResourceLoader.exists(ROCK_ATLAS_PATH):
		rock_atlas_tex = load(ROCK_ATLAS_PATH)
	if ResourceLoader.exists(CLIFF_TEX_PATH):
		cliff_tex = load(CLIFF_TEX_PATH)
	print("=== ПОРОДЫ: атлас %s | скала %s ===" % [
		"ЕСТЬ" if rock_atlas_tex else "НЕТ", "ЕСТЬ" if cliff_tex else "НЕТ"])

func _build_terrain_material() -> void:
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode blend_mix, depth_draw_opaque, cull_back, diffuse_burley, specular_schlick_ggx;
uniform sampler2D sat_tex : source_color, filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2D macro_tex : filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D micro_tex : filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D tex_duff : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D tex_gravel : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D tex_shards : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D rock_atlas : source_color, filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2D cliff_tex : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform bool has_geo = false;
uniform bool has_rock = false;
uniform bool has_cliff = false;
uniform bool is_winter = false;
uniform float macro_tile = 112.0;
uniform float micro_tile = 9.0;
uniform float detail_begin = 0.35;
uniform float detail_end = 9.0;
uniform float bump_strength = 1.5;
uniform float mottle_depth = 0.30;
uniform float height_ref = 1480.0;
uniform float rock_scale = 26.0;
varying vec3 v_world;
varying vec3 v_nrm;
varying float v_h;
vec3 sat_fix(vec3 c) {
	float bc = max(0.0, c.b - max(c.r, c.g));
	c.b -= bc * 0.72;
	c.r += bc * 0.12;
	float l = dot(c, vec3(0.299, 0.587, 0.114));
	return mix(vec3(l), c, 1.24) * 0.94;
}
vec3 atlas_cell(vec2 wxz, float idx) {
	vec2 cid = vec2(mod(idx, 3.0), floor(idx / 3.0));
	vec2 f = clamp(fract(wxz / rock_scale), 0.02, 0.98);
	return texture(rock_atlas, (cid + f) / 3.0).rgb;
}
void vertex() {
	v_h = VERTEX.y;
	v_world = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	v_nrm = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
}
void fragment() {
	float px_m = max(length(dFdx(v_world.xz)), length(dFdy(v_world.xz)));
	float fine = 1.0 - smoothstep(detail_begin, detail_end, px_m);
	float geo = 1.0 - smoothstep(0.25, 1.60, px_m);
	float mid = 1.0 - smoothstep(detail_end, detail_end * 9.0, px_m);
	float hn = clamp(v_h / max(height_ref, 1.0), 0.0, 1.0);
	vec3 sat = sat_fix(texture(sat_tex, UV).rgb);
	vec3 sat_reg = sat_fix(textureLod(sat_tex, UV, 5.0).rgb);
	vec4 mac = texture(macro_tex, v_world.xz / macro_tile);
	vec4 mic = mix(vec4(0.5), texture(micro_tex, v_world.xz / micro_tile), fine);
	float mot = mac.r * 0.5 + mac.g * 0.3 + mac.b * 0.2 - 0.5;
	float dist = length(v_world - CAMERA_POSITION_WORLD);
	float slope = 1.0 - clamp(v_nrm.y, 0.0, 1.0);
	float warp = (mac.r - 0.5) * 0.08;
	float steep = smoothstep(0.20, 0.52, slope + warp);
	float peak = smoothstep(0.32, 0.66, hn);
	float rock_mask = clamp(max(steep, peak * 0.85), 0.0, 1.0);
	vec3 col = mix(sat_reg, sat, 0.60) * (1.0 + mot * mottle_depth);
	vec2 reg = floor(v_world.xz / 1900.0);
	float rh = fract(sin(dot(reg, vec2(12.9898, 78.233))) * 43758.5453);
	float ridx = floor(rh * 9.0);
	if (has_rock && rock_mask > 0.02) {
		vec3 rc = atlas_cell(v_world.xz, ridx);
		vec3 rc2 = atlas_cell(v_world.xz * 0.37 + vec2(311.0, 177.0), mod(ridx + 4.0, 9.0));
		rc = mix(rc, rc2, 0.35);
		float sun = clamp(dot(v_nrm, normalize(vec3(0.55, 0.42, 0.72))), 0.0, 1.0);
		rc *= 0.72 + 0.46 * sun;
		vec3 tint = normalize(sat_reg + vec3(0.05));
		rc *= mix(vec3(1.0), tint * 1.55, 0.30);
		col = mix(col, rc, rock_mask * (0.45 + 0.50 * mid));
	}
	if (has_cliff && steep > 0.35) {
		vec2 cuv = vec2(v_world.x * 0.6 + v_world.z * 0.4, v_h) / 52.0;
		vec3 cf = texture(cliff_tex, cuv).rgb;
		cf *= 0.74 + 0.42 * clamp(dot(v_nrm, normalize(vec3(0.55, 0.42, 0.72))), 0.0, 1.0);
		col = mix(col, cf, smoothstep(0.35, 0.68, steep) * 0.65 * mid);
	}
	if (has_geo && geo > 0.01 && rock_mask < 0.95) {
		vec2 wp = v_world.xz + (mac.ba - 0.5) * 14.0;
		vec3 duff = texture(tex_duff, wp * 1.15).rgb;
		vec3 gravel = texture(tex_gravel, wp * 0.65).rgb;
		vec3 shards = texture(tex_shards, wp * 0.50).rgb;
		vec3 soil = mix(duff * vec3(0.86, 0.80, 0.66), duff * vec3(1.10, 1.00, 0.80), mac.a);
		soil = mix(soil, vec3(0.17, 0.25, 0.13) * (0.80 + 0.4 * mic.r), mac.g * 0.55);
		float gw = clamp(mic.b * 0.70 + smoothstep(0.10, 0.30, slope) * 0.55, 0.0, 0.88);
		vec3 g = mix(soil, mix(gravel, shards, mac.b) * 1.02, gw);
		g = mix(g, g * 0.55 + sat * 0.62, 0.40);
		col = mix(col, g, geo * (1.0 - rock_mask) * 0.92);
	}
	col = mix(col, vec3(0.46, 0.52, 0.58), smoothstep(2600.0, 19000.0, dist) * 0.24);
	if (is_winter) {
		float hs = clamp(mac.b * 0.45 + mac.r * 0.35 + mic.r * 0.20, 0.0, 1.0);
		vec3 sc = mix(vec3(0.40, 0.52, 0.70), vec3(0.86, 0.90, 0.96), smoothstep(0.22, 0.80, hs));
		float scour = clamp(max(smoothstep(0.16, 0.42, slope), peak * 0.9), 0.0, 1.0);
		col = mix(sc, col * 0.78, scour * (0.55 + 0.45 * mac.a));
		ROUGHNESS = 0.90;
		SPECULAR = 0.12 * mid;
	} else {
		ROUGHNESS = clamp(0.93 + (mic.b - 0.5) * 0.04, 0.76, 0.98);
		SPECULAR = mix(0.03, 0.08, rock_mask) * mid;
	}
	ALBEDO = col;
	float mh = mic.r * 0.42 + mac.g * 0.18;
	float bg = mix(1.5, 3.0, rock_mask) * bump_strength * fine;
	NORMAL_MAP = normalize(vec3(-dFdx(mh) * bg, -dFdy(mh) * bg, 1.0)) * 0.5 + 0.5;
	NORMAL_MAP_DEPTH = mix(0.35, 0.62, rock_mask) * fine * bump_strength;
}
"""
	terrain_mat = ShaderMaterial.new()
	terrain_mat.shader = sh
	if cached_sat_tex:
		terrain_mat.set_shader_parameter("sat_tex", cached_sat_tex)
	terrain_mat.set_shader_parameter("macro_tex", macro_tex)
	terrain_mat.set_shader_parameter("micro_tex", micro_tex)
	terrain_mat.set_shader_parameter("macro_tile", MACRO_TILE_M)
	terrain_mat.set_shader_parameter("micro_tile", MICRO_TILE_M)
	terrain_mat.set_shader_parameter("height_ref", height_scale_m)
	terrain_mat.set_shader_parameter("detail_begin", detail_fade_begin_m)
	terrain_mat.set_shader_parameter("detail_end", detail_fade_end_m)
	terrain_mat.set_shader_parameter("bump_strength", bump_strength)
	terrain_mat.set_shader_parameter("mottle_depth", mottle_depth)
	var pairs := [["tex_duff", DUFF_TEX_PATH], ["tex_gravel", GRAVEL_TEX_PATH], ["tex_shards", SHARDS_TEX_PATH]]
	var ok: int = 0
	for p in pairs:
		if ResourceLoader.exists(p[1]):
			var t: Texture2D = load(p[1])
			if t:
				terrain_mat.set_shader_parameter(p[0], t)
				ok += 1
	terrain_mat.set_shader_parameter("has_geo", ok == pairs.size())
	if rock_atlas_tex:
		terrain_mat.set_shader_parameter("rock_atlas", rock_atlas_tex)
		terrain_mat.set_shader_parameter("has_rock", true)
	if cliff_tex:
		terrain_mat.set_shader_parameter("cliff_tex", cliff_tex)
		terrain_mat.set_shader_parameter("has_cliff", true)

# ================= СНЕГ =================

func _build_snow_patch() -> void:
	if snow_patch and is_instance_valid(snow_patch):
		snow_patch.queue_free()
	snow_h_img = Image.create(129, 129, false, Image.FORMAT_RF)
	snow_h_tex = ImageTexture.create_from_image(snow_h_img)
	var pm := PlaneMesh.new()
	pm.size = Vector2(56.0, 56.0)
	pm.subdivide_width = 80
	pm.subdivide_depth = 80
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode blend_mix, depth_draw_opaque, cull_back, diffuse_burley;
uniform sampler2D height_tex : filter_linear, repeat_disable;
uniform sampler2D trail_tex : filter_linear, repeat_disable;
uniform sampler2D micro_tex : filter_linear_mipmap, repeat_enable;
uniform vec2 patch_center = vec2(0.0);
uniform float patch_size = 128.0;
uniform vec2 trail_origin = vec2(0.0);
uniform float trail_size = 128.0;
uniform float micro_tile = 9.0;
uniform vec3 player_pos = vec3(0.0);
varying float v_d;
varying float v_h;
varying float v_fade;
varying vec2 v_w;
float base_y(vec2 wxz) {
	vec2 uv = (wxz - patch_center) / patch_size + vec2(0.5);
	return texture(height_tex, clamp(uv, 0.0, 1.0)).r;
}
float snow_h(vec2 xz, out float ind, out float dr) {
	dr = texture(micro_tex, xz / micro_tile).r;
	float h = dr * 0.15 + texture(micro_tex, xz / (micro_tile * 0.31)).g * 0.025;
	vec2 tuv = (xz - trail_origin) / trail_size + vec2(0.5);
	ind = 0.0;
	if (tuv.x > 0.0 && tuv.x < 1.0 && tuv.y > 0.0 && tuv.y < 1.0) ind = texture(trail_tex, tuv).r;
	ind = max(ind, smoothstep(0.42, 0.10, distance(xz, player_pos.xz)));
	return max(0.005, h - ind * 0.13);
}
void vertex() {
	vec3 wp = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	v_fade = 1.0 - smoothstep(0.55, 0.96, length(VERTEX.xz) / 28.0);
	v_w = wp.xz;
	float ind; float dr;
	float s = snow_h(wp.xz, ind, dr);
	float by = base_y(wp.xz);
	VERTEX.y = by + s * v_fade + 0.015;
	v_d = ind * v_fade;
	v_h = dr;
	float e = 0.16;
	float d1; float d2;
	float hx = base_y(wp.xz + vec2(e, 0.0)) + snow_h(wp.xz + vec2(e, 0.0), d1, d2) * v_fade;
	float hz = base_y(wp.xz + vec2(0.0, e)) + snow_h(wp.xz + vec2(0.0, e), d1, d2) * v_fade;
	float h0 = by + s * v_fade;
	NORMAL = normalize(vec3(h0 - hx, e, h0 - hz));
}
void fragment() {
	if (v_fade < 0.01) discard;
	float px = max(length(dFdx(v_w)), length(dFdy(v_w)));
	float fine = 1.0 - smoothstep(0.05, 0.45, px);
	vec4 mic = mix(vec4(0.5), texture(micro_tex, v_w / (micro_tile * 0.22)), fine);
	vec3 col = mix(vec3(0.42, 0.54, 0.72), vec3(0.92, 0.95, 0.99), smoothstep(0.18, 0.75, v_h));
	col = mix(col, vec3(0.28, 0.38, 0.56), v_d * 0.88);
	col += vec3(0.16, 0.18, 0.22) * smoothstep(0.90, 0.99, mic.a) * fine;
	ALBEDO = col;
	ALPHA = v_fade;
	ROUGHNESS = 0.84;
	SPECULAR = 0.18 * fine;
}
"""
	snow_patch_mat = ShaderMaterial.new()
	snow_patch_mat.shader = sh
	snow_patch_mat.set_shader_parameter("height_tex", snow_h_tex)
	snow_patch_mat.set_shader_parameter("micro_tex", micro_tex)
	snow_patch_mat.set_shader_parameter("micro_tile", MICRO_TILE_M)
	snow_patch_mat.set_shader_parameter("patch_size", 128.0)
	trail_img = Image.create(TRAIL_PX, TRAIL_PX, false, Image.FORMAT_R8)
	trail_img.fill(Color(0, 0, 0, 1))
	trail_tex = ImageTexture.create_from_image(trail_img)
	snow_patch_mat.set_shader_parameter("trail_tex", trail_tex)
	snow_patch_mat.set_shader_parameter("trail_size", TRAIL_M)
	snow_patch = MeshInstance3D.new()
	snow_patch.name = "SnowDetailPatch"
	snow_patch.mesh = pm
	snow_patch.material_override = snow_patch_mat
	snow_patch.custom_aabb = AABB(Vector3(-200, -2000, -200), Vector3(400, 4000, 400))
	snow_patch.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	snow_patch.visible = false
	add_child(snow_patch)
	snow_center = Vector2(1e9, 1e9)

func _update_snow(p: Vector3) -> void:
	var cx: float = roundf(p.x / 16.0) * 16.0
	var cz: float = roundf(p.z / 16.0) * 16.0
	if snow_center != Vector2(cx, cz):
		snow_center = Vector2(cx, cz)
		var lx: float = cx - terrain_offset.x
		var lz: float = cz - terrain_offset.z
		for z in range(129):
			for x in range(129):
				snow_h_img.set_pixel(x, z, Color(_terrain_h(lx - 64.0 + float(x), lz - 64.0 + float(z)) + terrain_offset.y, 0, 0, 1))
		snow_h_tex.update(snow_h_img)
		snow_patch_mat.set_shader_parameter("patch_center", Vector2(lx, lz))
	snow_patch.global_position = Vector3(cx, 0.0, cz)
	snow_patch_mat.set_shader_parameter("player_pos", p)

func _rebuild_trail(trail: PackedVector3Array, center: Vector3) -> void:
	if trail_img == null or trail_tex == null:
		return
	trail_origin = Vector2(roundf(center.x), roundf(center.z))
	trail_img.fill(Color(0, 0, 0, 1))
	var ppm: float = float(TRAIL_PX) / TRAIL_M
	for p in trail:
		if p.x > 9000.0:
			continue
		var ix: int = int(((p.x - trail_origin.x) + 64.0) * ppm)
		var iz: int = int(((p.z - trail_origin.y) + 64.0) * ppm)
		if ix >= 0 and ix < TRAIL_PX and iz >= 0 and iz < TRAIL_PX:
			trail_img.set_pixel(ix, iz, Color(1, 0, 0, 1))
	trail_tex.update(trail_img)
	snow_patch_mat.set_shader_parameter("trail_origin", trail_origin)

# ================= КЭШ =================

func _seg_count() -> int:
	if paths_manager and is_instance_valid(paths_manager) and "cached_segments" in paths_manager:
		var s: Array = paths_manager.get("cached_segments")
		if s != null:
			return s.size()
	return 0

func _watch_and_bake() -> void:
	var stable: int = 0
	var last: int = -1
	for _i in range(900):
		await get_tree().process_frame
		if not paths_manager or not is_instance_valid(paths_manager):
			var root := get_tree().current_scene
			if root:
				for n in root.find_children("*", "Node3D", true, false):
					if n.has_method("is_point_on_path"):
						paths_manager = n as Node3D
						break
		var sc := _seg_count()
		if sc == last:
			stable += 1
		else:
			stable = 0
			last = sc
		if stable >= 20 and not info_building and sc != info_built_seg:
			await _bake_info(sc)
			_bake_roads()
			_bake_veg_sat()
			stable = 0
			if not stream_on:
				_stream_start()
			if far_forest_enabled and not far_ready:
				_far_rebuild()

func _bake_info(seg: int) -> void:
	if info_building:
		return
	info_building = true
	info_ready = false
	var tmp := PackedFloat32Array()
	tmp.resize(INFO_FLOATS)
	var road := PackedByteArray()
	road.resize(INFO_TOTAL)
	if paths_manager and is_instance_valid(paths_manager) and "cached_segments" in paths_manager:
		var segs: Array = paths_manager.get("cached_segments")
		if segs != null:
			for sv in segs:
				if not (sv is Dictionary):
					continue
				var s: Dictionary = sv
				var a: Vector2 = s.get("a", Vector2.ZERO)
				var b: Vector2 = s.get("b", Vector2.ZERO)
				var hw: float = float(s.get("half_w", 6.0)) + 3.5
				var steps: int = maxi(1, int(ceilf(a.distance_to(b) / (INFO_STEP * 0.5))))
				var pad: int = int(ceilf(hw / INFO_STEP)) + 1
				for k in range(steps + 1):
					var p: Vector2 = a.lerp(b, float(k) / float(steps))
					var cx: int = int((p.x + INFO_HALF) / INFO_STEP)
					var cz: int = int((p.y + INFO_HALF) / INFO_STEP)
					for dz in range(-pad, pad + 1):
						for dx in range(-pad, pad + 1):
							var gx: int = cx + dx
							var gz: int = cz + dz
							if gx < 0 or gx >= INFO_DIM or gz < 0 or gz >= INFO_DIM:
								continue
							var cc := Vector2(-INFO_HALF + (float(gx) + 0.5) * INFO_STEP, -INFO_HALF + (float(gz) + 0.5) * INFO_STEP)
							if cc.distance_to(Geometry2D.get_closest_point_to_segment(cc, a, b)) <= hw + INFO_STEP * 0.72:
								road[gz * INFO_DIM + gx] = 1
	var t0: int = Time.get_ticks_usec()
	for gz in range(INFO_DIM):
		var wz: float = -INFO_HALF + (float(gz) + 0.5) * INFO_STEP
		for gx in range(INFO_DIM):
			var wx: float = -INFO_HALF + (float(gx) + 0.5) * INFO_STEP
			var cell: int = gz * INFO_DIM + gx
			var bi: int = cell * 6
			var lx: float = wx - terrain_offset.x
			var lz: float = wz - terrain_offset.z
			var h0: float = _terrain_h(lx, lz)
			var nrm := Vector3(h0 - _terrain_h(lx + 6.0, lz), 6.0, h0 - _terrain_h(lx, lz + 6.0)).normalized()
			var slope: float = 1.0 - clampf(nrm.y, 0.0, 1.0)
			var dep: float = (_terrain_h(lx, lz - 200.0) + _terrain_h(lx, lz + 200.0) + _terrain_h(lx - 200.0, lz) + _terrain_h(lx + 200.0, lz)) * 0.25 - h0
			var valley: float = clampf((1.0 - smoothstep(0.04, 0.16, slope)) * smoothstep(-0.5, 12.0, dep), 0.0, 1.0)
			var chan: float = _flow_at(lx, lz)
			tmp[bi] = slope
			tmp[bi + 1] = clampf(valley + chan * 0.5, 0.0, 1.0)
			tmp[bi + 2] = clampf(smoothstep(0.20, 0.46, slope) * (1.0 - chan * 0.6), 0.0, 1.0)
			tmp[bi + 3] = nrm.x
			tmp[bi + 4] = nrm.y
			tmp[bi + 5] = nrm.z
			if (cell & 127) == 0 and Time.get_ticks_usec() - t0 > BAKE_BUDGET_US:
				await get_tree().process_frame
				t0 = Time.get_ticks_usec()
	info_cache = tmp
	info_road = road
	info_built_seg = seg
	info_ready = true
	info_building = false
	print("=== КЭШ РАСТИТЕЛЬНОСТИ готов ===")

func _bake_roads() -> void:
	var m := PackedByteArray()
	m.resize(ROAD_TOTAL)
	if paths_manager and is_instance_valid(paths_manager) and "cached_segments" in paths_manager:
		var segs: Array = paths_manager.get("cached_segments")
		if segs != null:
			for sv in segs:
				if not (sv is Dictionary):
					continue
				var s: Dictionary = sv
				var a: Vector2 = s.get("a", Vector2.ZERO)
				var b: Vector2 = s.get("b", Vector2.ZERO)
				var hw: float = float(s.get("half_w", 6.0)) + 9.0
				var steps: int = maxi(1, int(ceilf(a.distance_to(b) / (ROAD_STEP * 0.5))))
				var pad: int = int(ceilf(hw / ROAD_STEP)) + 1
				for k in range(steps + 1):
					var p: Vector2 = a.lerp(b, float(k) / float(steps))
					var cx: int = int((p.x + ROAD_HALF) / ROAD_STEP)
					var cz: int = int((p.y + ROAD_HALF) / ROAD_STEP)
					for dz in range(-pad, pad + 1):
						for dx in range(-pad, pad + 1):
							var gx: int = cx + dx
							var gz: int = cz + dz
							if gx < 0 or gx >= ROAD_DIM or gz < 0 or gz >= ROAD_DIM:
								continue
							var cc := Vector2(-ROAD_HALF + (float(gx) + 0.5) * ROAD_STEP, -ROAD_HALF + (float(gz) + 0.5) * ROAD_STEP)
							if cc.distance_to(Geometry2D.get_closest_point_to_segment(cc, a, b)) <= hw + ROAD_STEP * 0.72:
								m[gz * ROAD_DIM + gx] = 1
	road_mask = m

func _bake_veg_sat() -> void:
	var path: String = FAST_SAT_PATH if ResourceLoader.exists(FAST_SAT_PATH) else FALLBACK_SAT_PATH
	if not ResourceLoader.exists(path):
		return
	var t: Texture2D = load(path)
	if t == null:
		return
	var img := t.get_image()
	if img.is_compressed():
		img.decompress()
	var target: int = mini(3072, maxi(img.get_width(), img.get_height()))
	img.resize(target, target, Image.INTERPOLATE_LANCZOS)
	img.convert(Image.FORMAT_RGBA8)
	veg_bytes = img.get_data()
	veg_w = img.get_width()
	veg_h = img.get_height()

func invalidate_vegetation_cache() -> void:
	info_built_seg = -1
	far_ready = false

# ================= ДАЛЬНИЙ ЛЕС =================

func _make_billboard() -> ArrayMesh:
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	st.set_uv(Vector2(0, 1)); st.add_vertex(Vector3(-0.5, 0, 0))
	st.set_uv(Vector2(1, 1)); st.add_vertex(Vector3(0.5, 0, 0))
	st.set_uv(Vector2(1, 0)); st.add_vertex(Vector3(0.5, 1, 0))
	st.set_uv(Vector2(0, 1)); st.add_vertex(Vector3(-0.5, 0, 0))
	st.set_uv(Vector2(1, 0)); st.add_vertex(Vector3(0.5, 1, 0))
	st.set_uv(Vector2(0, 0)); st.add_vertex(Vector3(-0.5, 1, 0))
	st.generate_normals()
	var m := st.commit()
	m.custom_aabb = AABB(Vector3(-40, -40, -40), Vector3(80, 80, 80))
	return m

func _measure_imp(tex: Texture2D) -> Dictionary:
	var out := {"rect": Vector4(0, 0, 1, 1), "aspect": 0.0}
	if tex == null:
		return out
	var img := tex.get_image()
	if img == null:
		return out
	if img.is_compressed():
		img.decompress()
	img.resize(IMP_SCAN_SIDE, IMP_SCAN_SIDE, Image.INTERPOLATE_BILINEAR)
	var ha := img.detect_alpha() != Image.ALPHA_NONE
	var mnx := IMP_SCAN_SIDE
	var mny := IMP_SCAN_SIDE
	var mxx := -1
	var mxy := -1
	for y in range(IMP_SCAN_SIDE):
		for x in range(IMP_SCAN_SIDE):
			var c := img.get_pixel(x, y)
			var solid: bool = c.a > IMP_ALPHA_CUT if ha else minf(c.r, minf(c.g, c.b)) < IMP_WHITE_CUT
			if solid:
				mnx = mini(mnx, x); mxx = maxi(mxx, x)
				mny = mini(mny, y); mxy = maxi(mxy, y)
	if mxx < 0:
		return out
	var pad := 2.0 / float(IMP_SCAN_SIDE)
	var u0 := clampf(float(mnx) / IMP_SCAN_SIDE - pad, 0.0, 1.0)
	var v0 := clampf(float(mny) / IMP_SCAN_SIDE - pad, 0.0, 1.0)
	var u1 := clampf(float(mxx + 1) / IMP_SCAN_SIDE + pad, 0.0, 1.0)
	var v1 := clampf(float(mxy + 1) / IMP_SCAN_SIDE + pad, 0.0, 1.0)
	var w := maxf(0.02, u1 - u0)
	var h := maxf(0.02, v1 - v0)
	out["rect"] = Vector4(u0, v0, w, h)
	out["aspect"] = clampf((w / h) * (float(tex.get_width()) / float(maxi(1, tex.get_height()))), 0.10, 3.0)
	return out

func _imp_corr(info: Dictionary, base: float) -> float:
	if info.is_empty():
		return 1.0
	var a: float = float(info.get("aspect", 0.0))
	if a <= 0.001:
		return 1.0
	return clampf(a / base * far_width_scale, 0.15, 8.0)

func _classify(r: float, g: float, b: float) -> float:
	var mx := maxf(r, maxf(g, b))
	var mn := minf(r, minf(g, b))
	var l := r * 0.299 + g * 0.587 + b * 0.114
	var s := (mx - mn) / maxf(mx, 0.001)
	var ge := (g - r) / maxf(g, 0.001)
	if b > g * 1.12 and ge < 0.10: return 0.0
	if l > 0.70 and s < 0.20: return 0.0
	if s < 0.13: return 0.0
	if l > 0.52 and s < 0.26: return 0.0
	if ge < 0.06: return 0.0
	if b > g * 1.20: return 0.0
	return clampf(ge * 3.2, 0.0, 1.0) * (1.0 - smoothstep(0.16, 0.48, l))

func _veg_at(lx: float, lz: float) -> float:
	if veg_w < 2 or veg_bytes.is_empty():
		return 0.0
	var half := map_size_meters * 0.5
	var fx := clampf((lx + half) / map_size_meters, 0.0, 1.0) * float(veg_w - 1)
	var fy := clampf((lz + half) / map_size_meters, 0.0, 1.0) * float(veg_h - 1)
	var x0 := int(fx)
	var y0 := int(fy)
	var x1 := mini(x0 + 1, veg_w - 1)
	var y1 := mini(y0 + 1, veg_h - 1)
	var tx := fx - float(x0)
	var ty := fy - float(y0)
	var i00 := (y0 * veg_w + x0) * 4
	var i10 := (y0 * veg_w + x1) * 4
	var i01 := (y1 * veg_w + x0) * 4
	var i11 := (y1 * veg_w + x1) * 4
	if i11 + 2 >= veg_bytes.size():
		return 0.0
	var r := lerpf(lerpf(float(veg_bytes[i00]), float(veg_bytes[i10]), tx), lerpf(float(veg_bytes[i01]), float(veg_bytes[i11]), tx), ty) / 255.0
	var g := lerpf(lerpf(float(veg_bytes[i00 + 1]), float(veg_bytes[i10 + 1]), tx), lerpf(float(veg_bytes[i01 + 1]), float(veg_bytes[i11 + 1]), tx), ty) / 255.0
	var b := lerpf(lerpf(float(veg_bytes[i00 + 2]), float(veg_bytes[i10 + 2]), tx), lerpf(float(veg_bytes[i01 + 2]), float(veg_bytes[i11 + 2]), tx), ty) / 255.0
	return _classify(r, g, b)

func _far_shader(ta: Texture2D, tb: Texture2D, fia: float, fib: float, fo: float, base: float) -> ShaderMaterial:
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode skip_vertex_transform, cull_disabled, diffuse_lambert, specular_disabled, depth_draw_opaque;
uniform sampler2D imp_a : source_color, filter_linear_mipmap, repeat_disable;
uniform sampler2D imp_b : source_color, filter_linear_mipmap, repeat_disable;
uniform bool has_tex = false;
uniform float fade_in_a = 150.0;
uniform float fade_in_b = 260.0;
uniform float fade_out = 5000.0;
uniform bool is_winter = false;
uniform vec3 haze_col : source_color = vec3(0.55, 0.61, 0.68);
uniform vec4 rect_a = vec4(0.0, 0.0, 1.0, 1.0);
uniform vec4 rect_b = vec4(0.0, 0.0, 1.0, 1.0);
uniform float corr_a = 1.0;
uniform float corr_b = 1.0;
varying float v_vis;
varying float v_seed;
varying float v_haze;
varying float v_pick;
varying vec2 v_uv;
varying float v_px;
void vertex() {
	vec3 wp = (MODEL_MATRIX * vec4(0.0, 0.0, 0.0, 1.0)).xyz;
	float sx = length(MODEL_MATRIX[0].xyz);
	float sy = length(MODEL_MATRIX[1].xyz);
	float d = length(wp.xz - CAMERA_POSITION_WORLD.xz);
	v_vis = smoothstep(fade_in_a, fade_in_b, d) * (1.0 - smoothstep(fade_out * 0.86, fade_out, d));
	v_haze = smoothstep(fade_in_b, fade_out, d);
	v_seed = fract(sin(dot(wp.xz, vec2(12.9898, 78.233))) * 43758.5453);
	v_pick = step(v_seed, 0.5);
	vec4 r = mix(rect_b, rect_a, v_pick);
	sx *= mix(corr_b, corr_a, v_pick);
	v_uv = r.xy + UV * r.zw;
	v_px = d * 0.0016;
	vec3 cr = normalize(INV_VIEW_MATRIX[0].xyz);
	vec3 cu = normalize(INV_VIEW_MATRIX[1].xyz);
	vec3 w = wp + cr * (VERTEX.x * sx * v_vis) + cu * (VERTEX.y * sy * v_vis);
	VERTEX = (VIEW_MATRIX * vec4(w, 1.0)).xyz;
	NORMAL = normalize((VIEW_MATRIX * vec4(normalize(CAMERA_POSITION_WORLD - wp), 0.0)).xyz);
}
void fragment() {
	if (v_vis <= 0.02 || !has_tex) discard;
	vec4 s = (v_pick > 0.5) ? texture(imp_a, v_uv) : texture(imp_b, v_uv);
	float wc = 1.0 - smoothstep(0.74, 0.90, min(s.r, min(s.g, s.b)));
	float a = clamp(s.a * wc * 1.5, 0.0, 1.0);
	vec3 col = s.rgb * mix(0.72, 1.02, fract(v_seed * 7.3));
	if (is_winter) {
		float h = clamp(1.0 - UV.y, 0.0, 1.0);
		col = mix(vec3(0.26, 0.24, 0.22), vec3(0.78, 0.84, 0.92), clamp(h * 0.62, 0.0, 0.78));
	}
	col = mix(col, haze_col, v_haze * 0.46);
	ALBEDO = col;
	ALPHA = a * v_vis;
	ALPHA_SCISSOR_THRESHOLD = clamp(0.30 + v_px * 0.055, 0.30, 0.62);
	ROUGHNESS = 0.95;
	SPECULAR = 0.0;
}
"""
	var m := ShaderMaterial.new()
	m.shader = sh
	m.set_shader_parameter("fade_in_a", fia)
	m.set_shader_parameter("fade_in_b", fib)
	m.set_shader_parameter("fade_out", fo)
	m.set_shader_parameter("has_tex", ta != null)
	m.set_shader_parameter("rect_a", imp_info_a.get("rect", Vector4(0, 0, 1, 1)))
	m.set_shader_parameter("rect_b", imp_info_b.get("rect", Vector4(0, 0, 1, 1)))
	m.set_shader_parameter("corr_a", _imp_corr(imp_info_a, base))
	m.set_shader_parameter("corr_b", _imp_corr(imp_info_b, base))
	if ta: m.set_shader_parameter("imp_a", ta)
	if tb: m.set_shader_parameter("imp_b", tb)
	return m

func _far_no_cull(m: MultiMeshInstance3D) -> void:
	m.ignore_occlusion_culling = true
	m.extra_cull_margin = 16384.0
	m.custom_aabb = AABB(Vector3(-far_bounds, -2000, -far_bounds), Vector3(far_bounds * 2, 4500, far_bounds * 2))
	if "custom_aabb" in m.multimesh:
		m.multimesh.set("custom_aabb", m.custom_aabb)

func _far_radius() -> float:
	return minf(far_forest_km * 1000.0, map_size_meters * 0.46)

func _build_far_forest_nodes() -> void:
	var ta: Texture2D = load(LARCH_IMP_A) if ResourceLoader.exists(LARCH_IMP_A) else null
	var tb: Texture2D = load(LARCH_IMP_B) if ResourceLoader.exists(LARCH_IMP_B) else null
	if ta == null and tb: ta = tb
	if tb == null and ta: tb = ta
	imp_info_a = _measure_imp(ta)
	imp_info_b = _measure_imp(tb)
	var aa: float = float(imp_info_a.get("aspect", 0.0))
	var ab: float = float(imp_info_b.get("aspect", 0.0))
	imp_aspect_avg = (aa + ab) * 0.5 if (aa > 0.001 and ab > 0.001) else maxf(maxf(aa, ab), IMP_ASPECT_TREE)
	var radius := _far_radius()
	far_bounds = radius * 2.2 + 2000.0
	var ascale := clampf((radius * radius) / 25000000.0, 0.05, 4.0)
	far_tree_cap = int(330000 * far_wall_multiplier * ascale)
	far_stlanik_cap = int(190000 * far_wall_multiplier * ascale)
	var mmt := MultiMesh.new()
	mmt.transform_format = MultiMesh.TRANSFORM_3D
	mmt.mesh = _make_billboard()
	mmt.instance_count = 1
	far_trees_mmi = MultiMeshInstance3D.new()
	far_trees_mmi.name = "FarForestLarch"
	far_trees_mmi.multimesh = mmt
	far_trees_mat = _far_shader(ta, tb, 150.0, 260.0, radius, IMP_ASPECT_TREE)
	mmt.mesh.surface_set_material(0, far_trees_mat)
	far_trees_mmi.material_override = far_trees_mat
	far_trees_mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	far_trees_mmi.visible = false
	add_child(far_trees_mmi)
	_far_no_cull(far_trees_mmi)
	var mms := MultiMesh.new()
	mms.transform_format = MultiMesh.TRANSFORM_3D
	mms.mesh = _make_billboard()
	mms.instance_count = 1
	far_stlanik_mmi = MultiMeshInstance3D.new()
	far_stlanik_mmi.name = "FarForestStlanik"
	far_stlanik_mmi.multimesh = mms
	far_stlanik_mat = _far_shader(ta, tb, 120.0, 220.0, radius * 0.85, IMP_ASPECT_BUSH)
	mms.mesh.surface_set_material(0, far_stlanik_mat)
	far_stlanik_mmi.material_override = far_stlanik_mat
	far_stlanik_mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	far_stlanik_mmi.visible = false
	add_child(far_stlanik_mmi)
	_far_no_cull(far_stlanik_mmi)

func _far_rebuild() -> void:
	if far_building or not far_forest_enabled or not info_ready or veg_bytes.is_empty():
		return
	if not tracked_player or not is_instance_valid(tracked_player):
		return
	far_building = true
	far_center = tracked_player.global_position
	far_done.clear()
	var radius := _far_radius()
	var c := Vector2(far_center.x, far_center.z)
	var att := maxi(100000, far_attempts)
	WorkerThreadPool.add_task(func() -> void: _far_sample(c, radius, att, true))
	WorkerThreadPool.add_task(func() -> void: _far_sample(c, radius * 0.85, int(att * 0.75), false))

func _quotas(cap: int, bi: float, b0: float, b1: float, b2: float, tw: float) -> Array[int]:
	var a0 := PI * maxf(1.0, b0 * b0 - bi * bi)
	var a1 := PI * maxf(1.0, b1 * b1 - b0 * b0)
	var a2 := PI * maxf(1.0, b2 * b2 - b1 * b1)
	var s0 := maxf(1.0, tw * far_spacing_near)
	var s1 := maxf(1.0, tw * far_spacing_mid)
	var s2 := maxf(1.0, tw * far_spacing_far)
	var n0 := a0 / (s0 * s0)
	var n1 := a1 / (s1 * s1)
	var n2 := a2 / (s2 * s2)
	var ns := maxf(1.0, n0 + n1 + n2)
	var q0 := int(float(cap) * n0 / ns)
	var q1 := int(float(cap) * n1 / ns)
	return [q0, q1, maxi(0, cap - q0 - q1)]

func _far_sample(center: Vector2, radius: float, attempts: int, trees: bool) -> void:
	var cap: int = far_tree_cap if trees else far_stlanik_cap
	var sr := radius / 5000.0
	var bi := (200.0 if trees else 140.0) * clampf(sr, 0.25, 1.0)
	var b0 := 1200.0 * sr
	var b1 := 3000.0 * sr
	var bh: float = far_tree_height if trees else far_stlanik_height
	var asp: float = IMP_ASPECT_TREE if trees else IMP_ASPECT_BUSH
	var tw := bh * imp_aspect_avg * far_width_scale
	var quota := _quotas(cap, bi, b0, b1, radius, tw)
	var placed: Array[int] = [0, 0, 0]
	var lo: Array[float] = [bi, b0, b1]
	var hi: Array[float] = [b0, b1, radius]
	var buf := PackedFloat32Array()
	buf.resize(cap * 12)
	var rng := RandomNumberGenerator.new()
	rng.seed = 880301 if trees else 449017
	var acc := 0
	var half := map_size_meters * 0.5
	var safe := half * 0.90
	var ox := terrain_offset.x
	var oz := terrain_offset.z
	var oy := terrain_offset.y
	var cache := info_cache
	var road := info_road
	var rm := road_mask
	var cok := cache.size() == INFO_FLOATS and road.size() == INFO_TOTAL
	var rok := rm.size() == ROAD_TOTAL
	var malt := height_scale_m * (0.62 if trees else 0.80)
	var mslp: float = 0.34 if trees else 0.46
	for _i in range(attempts):
		if acc >= cap:
			break
		var band := rng.randi() % 3
		if band == 0 and placed[0] >= quota[0]: band = 1
		if band == 1 and placed[1] >= quota[1]: band = 2
		if placed[band] >= quota[band]:
			continue
		var rr := sqrt(lerpf(lo[band] * lo[band], hi[band] * hi[band], rng.randf()))
		var an := rng.randf_range(0.0, TAU)
		var wx := center.x + cos(an) * rr
		var wz := center.y + sin(an) * rr
		var lx := wx - ox
		var lz := wz - oz
		if maxf(absf(lx), absf(lz)) > safe:
			continue
		if _veg_at(lx, lz) < far_veg_min:
			continue
		if rok:
			var rgx := int((wx + ROAD_HALF) / ROAD_STEP)
			var rgz := int((wz + ROAD_HALF) / ROAD_STEP)
			if rgx >= 0 and rgx < ROAD_DIM and rgz >= 0 and rgz < ROAD_DIM:
				if rm[rgz * ROAD_DIM + rgx] != 0:
					continue
		var gy := _terrain_h(lx, lz) + oy
		if gy <= -400.0 or gy > malt:
			continue
		var sl := 0.0
		if cok and absf(wx) < INFO_HALF and absf(wz) < INFO_HALF:
			var gx := clampi(int((wx + INFO_HALF) / INFO_STEP), 0, INFO_DIM - 1)
			var gz := clampi(int((wz + INFO_HALF) / INFO_STEP), 0, INFO_DIM - 1)
			var cl := gz * INFO_DIM + gx
			if road[cl] != 0:
				continue
			sl = cache[cl * 6]
		else:
			var hx := _terrain_h(lx + 5.0, lz) + oy
			var hz := _terrain_h(lx, lz + 5.0) + oy
			sl = 1.0 - clampf(Vector3(gy - hx, 5.0, gy - hz).normalized().y, 0.0, 1.0)
		if sl > mslp:
			continue
		if lakes_manager and is_instance_valid(lakes_manager):
			if bool(lakes_manager.call("is_point_in_lake", wx, wz, 10.0)):
				continue
		var veg := _veg_at(lx, lz)
		var fade := 1.0 - smoothstep(malt * 0.80, malt, gy)
		if rng.randf() > clampf(far_base_density + (1.0 - far_base_density) * veg, 0.0, 1.0) * fade:
			continue
		var h := bh * rng.randf_range(0.80, 1.30)
		var o := acc * 12
		buf[o] = h * asp; buf[o + 1] = 0; buf[o + 2] = 0; buf[o + 3] = wx
		buf[o + 4] = 0; buf[o + 5] = h; buf[o + 6] = 0; buf[o + 7] = gy - 0.35
		buf[o + 8] = 0; buf[o + 9] = 0; buf[o + 10] = 1; buf[o + 11] = wz
		acc += 1
		placed[band] += 1
	far_mutex.lock()
	far_done.append({"trees": trees, "buf": buf, "count": acc})
	far_mutex.unlock()

func _far_flush() -> void:
	if far_done.is_empty():
		return
	far_mutex.lock()
	var jobs := far_done.duplicate()
	far_done.clear()
	far_mutex.unlock()
	for j: Dictionary in jobs:
		var trees: bool = j["trees"]
		var cnt: int = j["count"]
		var m: MultiMeshInstance3D = far_trees_mmi if trees else far_stlanik_mmi
		if not is_instance_valid(m):
			continue
		if cnt <= 0:
			m.visible = false
			continue
		var src: PackedFloat32Array = j["buf"]
		var tr := PackedFloat32Array()
		tr.resize(cnt * 12)
		for k in range(cnt * 12):
			tr[k] = src[k]
		m.multimesh.instance_count = cnt
		m.multimesh.buffer = tr
		_far_no_cull(m)
		m.visible = true
		print("=== ДАЛЬНИЙ ЛЕС: %s %d шт ===" % ["лиственница" if trees else "стланик", cnt])
	far_ready = true
	far_building = false

# ================= СТРИМИНГ =================

func _stream_start() -> void:
	var root := get_tree().current_scene
	if root == null:
		return
	_stream_scan(root)
	for m: Dictionary in stream_managers:
		var n = m["node"]
		if not is_instance_valid(n) or not ("far_ring_radius_cells" in n):
			continue
		var fn := ""
		if "trees_per_variant_in_cell" in n:
			n.set("far_ring_radius_cells", 1)
			if "far_trees_per_cell" in n: n.set("far_trees_per_cell", 0)
			fn = "_init_larch_streaming"
		elif "far_bushes_per_cell" in n:
			n.set("far_ring_radius_cells", 1)
			n.set("far_bushes_per_cell", 0)
			fn = "_init_stlanik_streaming"
		if fn != "" and n.has_method(fn):
			n.call(fn)
	if not tracked_player or not is_instance_valid(tracked_player):
		tracked_player = _find_player_node(root)
	if tracked_player:
		stream_prev = tracked_player.global_position
	stream_on = true
	stream_burst_until = stream_now + BURST_LEN

func _stream_scan(root: Node) -> void:
	stream_managers.clear()
	stream_fades.clear()
	for n: Node in root.find_children("*", "Node3D", true, false):
		if n == self or not ("cell_size" in n):
			continue
		var d: Dictionary = {}
		if "active_grass_cells" in n:
			d = {"active": "active_grass_cells", "flight": "in_flight_grass", "pending": "pending_grass_cells", "center": "last_grass_cell", "dispatch": "_dispatch_grass_cell"}
		elif "in_flight_near" in n and "kurum_rocks_per_variant" not in n:
			d = {"active": "active_cells", "flight": "in_flight_near", "pending": "pending_cells", "center": "last_center_cell", "dispatch": "_dispatch_near_cell"}
		elif "in_flight_cells" in n:
			d = {"active": "active_cells", "flight": "in_flight_cells", "pending": "pending_cells", "center": "last_center_cell", "dispatch": "_dispatch_cell"}
		if d.is_empty():
			continue
		var ok := true
		for k: String in ["active", "flight", "pending", "center"]:
			if not (d[k] in n):
				ok = false
				break
		if not ok or not n.has_method(d["dispatch"]):
			continue
		stream_managers.append({"node": n, "map": d, "ids": [], "cc": -1, "dirty": true})

func _stream_nodes(m: Dictionary) -> void:
	var n = m["node"]
	if not is_instance_valid(n):
		return
	var cc: int = n.get_child_count()
	if cc == int(m["cc"]) and not bool(m["dirty"]):
		return
	m["cc"] = cc
	m["dirty"] = false
	var ids: Array[int] = []
	for ch in n.get_children():
		if ch is MultiMeshInstance3D:
			ids.append((ch as MultiMeshInstance3D).get_instance_id())
	m["ids"] = ids

func _sd(m: Dictionary, k: String) -> Dictionary:
	var n = m["node"]
	if not is_instance_valid(n):
		return {}
	var v = n.get(m["map"][k])
	return v if v is Dictionary else {}

func _sc(m: Dictionary, w: Vector3) -> Vector2i:
	var cs: float = float(m["node"].get("cell_size"))
	return Vector2i(int(floorf(w.x / cs)), int(floorf(w.z / cs)))

func _sdisp(m: Dictionary, c: Vector2i) -> void:
	var n = m["node"]
	if not is_instance_valid(n):
		return
	if "shutting_down" in n and bool(n.get("shutting_down")):
		return
	if "terrain_builder" in n:
		var tb = n.get("terrain_builder")
		if tb == null or not is_instance_valid(tb):
			return
	if _sd(m, "active").has(c) or _sd(m, "flight").has(c):
		return
	n.call(m["map"]["dispatch"], c)

func _stream_tick(delta: float) -> void:
	stream_now += delta
	if not stream_on:
		return
	if not tracked_player or not is_instance_valid(tracked_player):
		var r := get_tree().current_scene
		if r: tracked_player = _find_player_node(r)
		return
	stream_scan_cd -= delta
	if stream_scan_cd <= 0.0:
		stream_scan_cd = 4.0
		var r2 := get_tree().current_scene
		if r2:
			var known: Dictionary = {}
			for m: Dictionary in stream_managers:
				if is_instance_valid(m["node"]): known[m["node"]] = true
			for n: Node in r2.find_children("*", "Node3D", true, false):
				if n != self and ("cell_size" in n) and not known.has(n) and ("in_flight_cells" in n or "in_flight_near" in n or "active_grass_cells" in n):
					_stream_scan(r2)
					break
	var p := tracked_player.global_position
	var st := Vector2(p.x - stream_prev.x, p.z - stream_prev.z).length()
	if st > TELEPORT_DIST:
		stream_burst_until = stream_now + BURST_LEN
		for m: Dictionary in stream_managers:
			var n = m["node"]
			if not is_instance_valid(n):
				continue
			var a: Array = n.get(m["map"]["pending"])
			if a != null: a.clear()
			n.set(m["map"]["center"], Vector2i(99999, 99999))
			m["dirty"] = true
		stream_vel = Vector2.ZERO
	elif delta > 0.0001:
		var inst := Vector2(p.x - stream_prev.x, p.z - stream_prev.z) / delta
		stream_vel = stream_vel.lerp(inst, clampf(delta * 6.0, 0.0, 1.0))
	stream_prev = p
	var dead := false
	for m: Dictionary in stream_managers:
		_stream_nodes(m)
		for idv in m["ids"]:
			var o = instance_from_id(int(idv))
			if o == null:
				dead = true
				continue
			var mm := o as MultiMeshInstance3D
			if mm == null:
				continue
			var was: bool = bool(mm.get_meta("_sw", false))
			if mm.visible and not was:
				mm.set_meta("_sw", true)
				mm.transparency = 1.0
				stream_fades.append({"id": int(idv), "t": 0.0})
			elif not mm.visible and was:
				mm.set_meta("_sw", false)
				mm.transparency = 0.0
	if dead:
		for m: Dictionary in stream_managers:
			m["dirty"] = true
	var i := stream_fades.size() - 1
	while i >= 0:
		var f: Dictionary = stream_fades[i]
		var o2 = instance_from_id(int(f["id"]))
		if o2 == null:
			stream_fades.remove_at(i)
			i -= 1
			continue
		var mm2 := o2 as MultiMeshInstance3D
		if mm2 == null or not mm2.visible:
			stream_fades.remove_at(i)
			i -= 1
			continue
		var t: float = float(f["t"]) + delta / FADE_SEC
		if t >= 1.0:
			mm2.transparency = 0.0
			stream_fades.remove_at(i)
		else:
			f["t"] = t
			mm2.transparency = clampf(1.0 - t * t * (3.0 - 2.0 * t), 0.0, 1.0)
		i -= 1
	var burst := stream_now < stream_burst_until
	var ahead := p
	if stream_vel.length() > 0.15:
		var d := stream_vel.normalized()
		ahead = p + Vector3(d.x * LEAD_METERS, 0.0, d.y * LEAD_METERS)
	var conc := BURST_CONC if burst else WALK_CONC
	var span := 2 if burst else 1
	for m: Dictionary in stream_managers:
		var n = m["node"]
		if not is_instance_valid(n):
			continue
		if _sd(m, "flight").size() >= conc:
			continue
		var ring: int = int(n.get("ring_radius_cells")) if "ring_radius_cells" in n else 2
		var cen := _sc(m, p)
		var tgt := _sc(m, ahead)
		var q: Array[Vector2i] = []
		for dx in range(-span, span + 1):
			for dz in range(-span, span + 1):
				var c := Vector2i(tgt.x + dx, tgt.y + dz)
				if absi(c.x - cen.x) > ring or absi(c.y - cen.y) > ring:
					continue
				q.append(c)
		q.sort_custom(func(a: Vector2i, b: Vector2i) -> bool: return a.distance_squared_to(cen) < b.distance_squared_to(cen))
		for c: Vector2i in q:
			if _sd(m, "flight").size() >= conc:
				break
			_sdisp(m, c)

func _process(delta: float) -> void:
	if Engine.is_editor_hint() or not terrain_ready:
		return
	if not tracked_player or not is_instance_valid(tracked_player):
		var r := get_tree().current_scene
		if r: tracked_player = _find_player_node(r)
		return
	var p := tracked_player.global_position
	_guard_player(p)
	p = tracked_player.global_position
	_update_collision(p)
	_update_lod(p, false)
	var winter := false
	if terrain_mat:
		var w = terrain_mat.get_shader_parameter("is_winter")
		winter = bool(w) if w != null else false
		terrain_mat.set_shader_parameter("detail_begin", detail_fade_begin_m)
		terrain_mat.set_shader_parameter("detail_end", detail_fade_end_m)
		terrain_mat.set_shader_parameter("bump_strength", bump_strength)
		terrain_mat.set_shader_parameter("mottle_depth", mottle_depth)
		if winter and snow_patch_mat and trail_img:
			var tp = terrain_mat.get_shader_parameter("trail")
			if tp != null and p.distance_to(_last_trail_pos) >= 0.28:
				_last_trail_pos = p
				_rebuild_trail(tp, p)
	if snow_patch and snow_patch_mat:
		snow_patch.visible = winter
		if winter:
			_update_snow(p)
	if far_trees_mat:
		far_trees_mat.set_shader_parameter("is_winter", winter)
		far_trees_mat.set_shader_parameter("fade_out", _far_radius())
		far_trees_mat.set_shader_parameter("corr_a", _imp_corr(imp_info_a, IMP_ASPECT_TREE))
		far_trees_mat.set_shader_parameter("corr_b", _imp_corr(imp_info_b, IMP_ASPECT_TREE))
	if far_stlanik_mat:
		far_stlanik_mat.set_shader_parameter("is_winter", winter)
		far_stlanik_mat.set_shader_parameter("fade_out", _far_radius() * 0.85)
		far_stlanik_mat.set_shader_parameter("corr_a", _imp_corr(imp_info_a, IMP_ASPECT_BUSH))
		far_stlanik_mat.set_shader_parameter("corr_b", _imp_corr(imp_info_b, IMP_ASPECT_BUSH))
	_far_flush()
	if far_forest_enabled and far_ready and not far_building:
		if Vector2(p.x - far_center.x, p.z - far_center.z).length() > FAR_REBUILD_DIST:
			_far_rebuild()
	_stream_tick(delta)
