extends Camera3D

# Ссылка на вашего персонажа в сцене World
@onready var player: CharacterBody3D = $"../Player"

# Отступ камеры от персонажа (X: влево/вправо, Y: высота, Z: расстояние сзади)
var offset := Vector3(0.0, 2.5, 4.5)

func _physics_process(delta: float) -> void:
	if player:
		# Плавное следование за позицией игрока
		var target_pos = player.global_position + offset
		global_position = global_position.lerp(target_pos, 5.0 * delta)
		# Камера всегда смотрит чуть выше ног персонажа (на уровень груди)
		look_at(player.global_position + Vector3(0, 1.0, 0))
