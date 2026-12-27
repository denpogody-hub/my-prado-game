extends CharacterBody3D

@export var walk_speed: float = 1.5
@export var run_speed: float = 3.8
@export var crouch_speed: float = 0.9
@export var step_calibration: float = 1.0

const JUMP_VELOCITY = 4.6
const MOUSE_SENSITIVITY = 0.003

@onready var anim_player: AnimationPlayer = $ModelPivot/player/AnimationPlayer
@onready var model: Node3D = $ModelPivot
@onready var camera_pivot: Node3D = $CameraPivot

var skeleton: Skeleton3D
var hips_idx: int = -1
var hips_base_pos: Vector3 = Vector3.ZERO

var is_crouching: bool = false
var is_sitting: bool = false
var is_driving: bool = false
var is_carrying: bool = false
var is_pushing: bool = false
var is_cold: bool = false
var has_flashlight: bool = false

var was_in_air: bool = false
var air_time: float = 0.0
var jump_anim_timer: float = 0.0
var land_timer: float = 0.0
var action_timer: float = 0.0
var idle_timer: float = 0.0

var spot_light: SpotLight3D
var help_panel: PanelContainer
var car_node: Node3D
var larch_manager: Node3D
var saved_pos_before_car: Vector3 = Vector3.ZERO

func _ready() -> void:
	collision_layer = 2
	collision_mask = 1
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	var loop_list := [
		"Idle", "Walk", "Run", "Crouch_Idle", "Crouch_Walk",
		"Fall_Idle", "Sit_Ground", "Driving", "Cold_Idle",
		"Flashlight_Idle", "Flashlight_Walk", "Carry_Walk", "Push_Heavy"
	]
	if anim_player:
		for anim_name in anim_player.get_animation_list():
			var anim := anim_player.get_animation(anim_name)
			var real_end := 0.0
			for t in range(anim.get_track_count()):
				var kc := anim.track_get_key_count(t)
				if kc > 0:
					real_end = maxf(real_end, anim.track_get_key_time(t, kc - 1))
				var path_str := String(anim.track_get_path(t)).to_lower()
				if anim.track_get_type(t) == Animation.TYPE_POSITION_3D and ("hips" in path_str or "pelvis" in path_str or "armature" in path_str):
					if kc > 0:
						var p0: Vector3 = anim.track_get_key_value(t, 0)
						for k in range(kc):
							var pk: Vector3 = anim.track_get_key_value(t, k)
							anim.track_set_key_value(t, k, Vector3(p0.x, pk.y, p0.z))
			if real_end > 0.05:
				anim.length = real_end
			if anim_name in loop_list:
				anim.loop_mode = Animation.LOOP_LINEAR

	var skels := model.find_children("*", "Skeleton3D", true, false)
	if skels.size() > 0:
		skeleton = skels[0]
		for b in range(skeleton.get_bone_count()):
			var bname := skeleton.get_bone_name(b).to_lower()
			if "hips" in bname or "pelvis" in bname:
				hips_idx = b
				hips_base_pos = skeleton.get_bone_pose_position(hips_idx)
				break

	spot_light = SpotLight3D.new()
	spot_light.light_energy = 5.0
	spot_light.light_color = Color(1.0, 0.96, 0.88)
	spot_light.spot_range = 38.0
	spot_light.spot_angle = 34.0
	spot_light.position = Vector3(0.22, 1.38, 0.35)
	spot_light.rotation_degrees.y = 180.0
	spot_light.rotation_degrees.x = -6.0
	spot_light.visible = false
	model.add_child(spot_light)

	_find_car_in_scene()
	_find_larch_manager()
	_build_f2_help_menu()
	_play_anim("Idle", 0.2, 1.0)

func _find_larch_manager() -> void:
	var root := get_tree().current_scene
	if not root:
		return
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("try_chop_forest"):
			larch_manager = n as Node3D
			break

func _find_car_in_scene() -> void:
	var root := get_tree().current_scene
	if not root:
		return
	for n in root.find_children("*", "Node3D", true, false):
		var low := n.name.to_lower()
		if ("prado" in low or "car" in low or "vehicle" in low or "toyota" in low) and n != self:
			car_node = n
			break

func _build_f2_help_menu() -> void:
	var layer := CanvasLayer.new()
	add_child(layer)
	help_panel = PanelContainer.new()
	help_panel.visible = false
	help_panel.position = Vector2(30, 30)
	layer.add_child(help_panel)
	var margin := MarginContainer.new()
	for s in ["margin_left", "margin_right", "margin_top", "margin_bottom"]:
		margin.add_theme_constant_override(s, 14)
	help_panel.add_child(margin)
	var lbl := Label.new()
	lbl.text = (
		"УПРАВЛЕНИЕ ПЕРСОНАЖЕМ (F2 — скрыть/показать)\n"
		+ "WASD / Стрелки — Шаг | Shift — Бег | Пробел — Прыжок\n"
		+ "ПКМ (правый клик) у дерева — Меню действий (ветки / рубка)\n"
		+ "C — Присесть / красться | X — Сесть у костра | F — Фонарик\n"
		+ "E — Сломать ветки / подобрать | G — Рубить дерево / брёвна\n"
		+ "V — Нести груз | T — Толкать | Z — Греться | R — Авто"
	)
	margin.add_child(lbl)

func _process(_delta: float) -> void:
	if skeleton and hips_idx != -1:
		var p := skeleton.get_bone_pose_position(hips_idx)
		skeleton.set_bone_pose_position(hips_idx, Vector3(hips_base_pos.x, p.y, hips_base_pos.z))
	if is_driving and car_node:
		global_position = car_node.global_position + car_node.global_transform.basis * Vector3(-0.42, 0.55, 0.15)
		model.rotation.y = car_node.global_rotation.y

func _reset_modes() -> void:
	is_crouching = false
	is_sitting = false
	is_carrying = false
	is_pushing = false
	is_cold = false

func _toggle_car() -> void:
	if not car_node:
		_find_car_in_scene()
	if not is_driving:
		if car_node and global_position.distance_to(car_node.global_position) > 6.5:
			return
		_reset_modes()
		is_driving = true
		saved_pos_before_car = global_position
		$CollisionShape3D.disabled = true
		action_timer = 1.2
		_play_anim("Enter_Car", 0.15, 1.1, true)
	else:
		is_driving = false
		$CollisionShape3D.disabled = false
		if car_node:
			global_position = car_node.global_position + car_node.global_transform.basis * Vector3(-1.65, 0.2, 0.0)
		else:
			global_position = saved_pos_before_car
		action_timer = 1.1
		_play_anim("Exit_Car", 0.15, 1.1, true)
func perform_forest_interact_action() -> void:
	if is_driving:
		return
	is_sitting = false
	action_timer = 1.5
	_play_anim("Interact_Low" if is_crouching else "Interact_Mid", 0.15, 1.0, true)
	_trigger_delayed_forest_action(false)

func perform_forest_chop_action() -> void:
	if is_driving or action_timer > 0.25:
		return
	_reset_modes()
	action_timer = 1.4
	_play_anim("Chop_Wood", 0.15, 1.0, true)
	_trigger_delayed_forest_action(true)

func _trigger_delayed_forest_action(is_chop: bool) -> void:
	await get_tree().create_timer(0.52).timeout
	if not is_instance_valid(self):
		return
	if not larch_manager or not is_instance_valid(larch_manager):
		_find_larch_manager()
	if not larch_manager:
		return
	if is_chop:
		var forward_dir := model.global_transform.basis.z.normalized()
		larch_manager.call("try_chop_forest", global_position, forward_dir)
	else:
		larch_manager.call("try_interact_forest", global_position)

func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseMotion and Input.mouse_mode == Input.MOUSE_MODE_CAPTURED:
		camera_pivot.rotate_y(-event.relative.x * MOUSE_SENSITIVITY)
		camera_pivot.rotation.x -= event.relative.y * MOUSE_SENSITIVITY
		camera_pivot.rotation.x = clamp(camera_pivot.rotation.x, deg_to_rad(-60), deg_to_rad(30))

	if event is InputEventMouseButton and event.pressed:
		if event.button_index == MOUSE_BUTTON_RIGHT and not is_driving:
			if not larch_manager or not is_instance_valid(larch_manager):
				_find_larch_manager()
			if larch_manager and larch_manager.has_method("toggle_context_menu_at"):
				larch_manager.call("toggle_context_menu_at", global_position)
		elif event.button_index == MOUSE_BUTTON_LEFT and Input.mouse_mode == Input.MOUSE_MODE_VISIBLE:
			var menu_open := false
			if larch_manager and larch_manager.has_method("is_context_menu_open"):
				menu_open = bool(larch_manager.call("is_context_menu_open"))
			if not menu_open:
				Input.mouse_mode = Input.MOUSE_MODE_CAPTURED

	if event is InputEventKey and event.pressed and not event.echo:
		if event.keycode == KEY_F2 and help_panel:
			help_panel.visible = not help_panel.visible
		elif event.keycode == KEY_R:
			_toggle_car()
		elif not is_driving:
			if event.keycode == KEY_C:
				var next_c := not is_crouching
				_reset_modes()
				is_crouching = next_c
			elif event.keycode == KEY_X:
				var next_s := not is_sitting
				_reset_modes()
				is_sitting = next_s
			elif event.keycode == KEY_V:
				var next_v := not is_carrying
				_reset_modes()
				is_carrying = next_v
			elif event.keycode == KEY_T:
				var next_t := not is_pushing
				_reset_modes()
				is_pushing = next_t
			elif event.keycode == KEY_Z:
				var next_z := not is_cold
				_reset_modes()
				is_cold = next_z
			elif event.keycode == KEY_F:
				has_flashlight = not has_flashlight
				if spot_light:
					spot_light.visible = has_flashlight
			elif event.keycode == KEY_E:
				perform_forest_interact_action()
			elif event.keycode == KEY_G:
				perform_forest_chop_action()

	if event.is_action_pressed("ui_cancel"):
		if larch_manager and larch_manager.has_method("close_context_menu") and bool(larch_manager.call("is_context_menu_open")):
			larch_manager.call("close_context_menu")
		else:
			Input.mouse_mode = Input.MOUSE_MODE_VISIBLE

func _play_anim(anim_name: String, blend: float = 0.2, speed: float = 1.0, force_restart: bool = false) -> void:
	if anim_player and anim_player.has_animation(anim_name):
		anim_player.speed_scale = speed
		if force_restart or anim_player.current_animation != anim_name:
			anim_player.play(anim_name, blend)

func _physics_process(delta: float) -> void:
	if land_timer > 0.0:
		land_timer -= delta
	if action_timer > 0.0:
		action_timer -= delta
	if jump_anim_timer > 0.0:
		jump_anim_timer -= delta

	if is_driving:
		if action_timer <= 0.0:
			_play_anim("Driving", 0.25, 1.0)
		return

	var on_floor := is_on_floor()
	if not on_floor:
		velocity.y -= 9.8 * delta
		was_in_air = true
		air_time += delta
	else:
		if was_in_air:
			was_in_air = false
			if air_time > 0.45 and jump_anim_timer <= 0.0:
				land_timer = 0.28
				_play_anim("Land", 0.08, 1.3, true)
			air_time = 0.0

	if Input.is_action_just_pressed("ui_accept") and on_floor:
		_reset_modes()
		action_timer = 0.0
		land_timer = 0.0
		jump_anim_timer = 0.58
		velocity.y = JUMP_VELOCITY
		_play_anim("Jump", 0.05, 1.35, true)
		if anim_player and anim_player.has_animation("Jump"):
			anim_player.seek(0.22, true)

	var move_x := float(Input.is_physical_key_pressed(KEY_D) or Input.is_action_pressed("ui_right")) - float(Input.is_physical_key_pressed(KEY_A) or Input.is_action_pressed("ui_left"))
	var move_z := float(Input.is_physical_key_pressed(KEY_S) or Input.is_action_pressed("ui_down")) - float(Input.is_physical_key_pressed(KEY_W) or Input.is_action_pressed("ui_up"))
	var input_dir := Vector2(move_x, move_z)
	if input_dir.length() > 1.0:
		input_dir = input_dir.normalized()

	var cam_basis := camera_pivot.global_transform.basis
	var direction := (cam_basis * Vector3(input_dir.x, 0, input_dir.y))
	direction.y = 0
	direction = direction.normalized()

	if direction and (is_sitting or is_cold):
		is_sitting = false
		is_cold = false

	var is_shift := Input.is_key_pressed(KEY_SHIFT)
	var current_speed := walk_speed
	if is_crouching:
		current_speed = crouch_speed
	elif is_carrying or is_pushing:
		current_speed = 1.15
	elif is_shift:
		current_speed = run_speed

	if direction:
		idle_timer = 0.0
		velocity.x = direction.x * current_speed
		velocity.z = direction.z * current_speed
		var target_angle = atan2(direction.x, direction.z)
		model.rotation.y = lerp_angle(model.rotation.y, target_angle, 10.0 * delta)
		
		if jump_anim_timer <= 0.0 and land_timer <= 0.0 and action_timer <= 0.0:
			if not on_floor and air_time > 0.5:
				_play_anim("Fall_Idle", 0.15, 1.0)
			elif is_crouching:
				_play_anim("Crouch_Walk", 0.2, step_calibration)
			elif is_carrying and anim_player.has_animation("Carry_Walk"):
				_play_anim("Carry_Walk", 0.2, step_calibration)
			elif is_pushing and anim_player.has_animation("Push_Heavy"):
				_play_anim("Push_Heavy", 0.2, step_calibration)
			elif is_shift and anim_player.has_animation("Run"):
				_play_anim("Run", 0.18, step_calibration)
			elif has_flashlight and anim_player.has_animation("Flashlight_Walk"):
				_play_anim("Flashlight_Walk", 0.2, step_calibration)
			else:
				_play_anim("Walk", 0.2, step_calibration)
	else:
		velocity.x = move_toward(velocity.x, 0, current_speed)
		velocity.z = move_toward(velocity.z, 0, current_speed)
		
		if jump_anim_timer <= 0.0 and land_timer <= 0.0 and action_timer <= 0.0:
			if not on_floor and air_time > 0.5:
				_play_anim("Fall_Idle", 0.15, 1.0)
			elif is_sitting and anim_player.has_animation("Sit_Ground"):
				_play_anim("Sit_Ground", 0.25, 1.0)
			elif is_cold and anim_player.has_animation("Cold_Idle"):
				_play_anim("Cold_Idle", 0.25, 1.0)
			elif is_crouching:
				_play_anim("Crouch_Idle", 0.2, 1.0)
			elif has_flashlight and anim_player.has_animation("Flashlight_Idle"):
				_play_anim("Flashlight_Idle", 0.2, 1.0)
			else:
				idle_timer += delta
				if idle_timer > 8.0 and anim_player.has_animation("Look_Around"):
					_play_anim("Look_Around", 0.3, 1.0)
					if idle_timer > 12.0:
						idle_timer = 0.0
				else:
					_play_anim("Idle", 0.25, 1.0)

	move_and_slide()
