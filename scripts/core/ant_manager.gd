extends Node2D
class_name AntManager

# 蚂蚁管理器
@export var ant_scene: PackedScene  # 蚂蚁场景
@export var nest_position_node: Node2D  # 巢穴位置节点（辅助节点）
@export var nest_renderer: Node2D  # 巢穴渲染节点
@export var game_config: GameConfig  # 游戏配置引用

var nest_position: Vector2 = Vector2(400, 300)  # 巢穴位置
var viewport_rect: Rect2  # 视口边界

## 蚂蚁会撞到的碰撞层。这里统一定义，蚂蚁侧也用同一个值做射线查询的 mask
## （取代已删除的「边界射线剔除」开关，见 game_config 里那段说明）。
## 注意它同时是两件事：筛选障碍物（收集包围盒）与射线 mask。
## 设为 0 等于「蚂蚁不撞任何东西」——避障会静默失效，不要这么用。
@export var obstacle_collision_mask: int = 2

## 地图内部可活动区域（由边界墙的实际碰撞形状推导，世界坐标）
## 不要用 get_viewport().get_visible_rect() 直接当边界 —— 它随窗口/拉伸设置变化，
## 在 headless 等环境下还可能返回与墙体不一致的尺寸（实测曾返回 2560×2560），
## 一旦与实际墙位置不符，蚂蚁的「是否靠近墙」判断就会失效。
var map_bounds: Rect2 = Rect2()

## 场景中所有障碍物的世界坐标包围盒（由 _collect_obstacle_boxes() 在启动时收集一次，
## 再注入给每只蚂蚁做射线剔除）。障碍物放在地图何处都不影响正确性。
var obstacle_boxes: Array = []

func _ready():
	if nest_position_node:
		nest_position = nest_position_node.position
	viewport_rect = get_viewport().get_visible_rect()
	map_bounds = _compute_map_bounds()
	obstacle_boxes = _collect_obstacle_boxes()
	spawn_ants()

## 收集场景中所有障碍物的世界包围盒（供蚂蚁剔除射线查询，见 ant.gd._near_obstacle）。
## 判定依据是碰撞层：形状所属 CollisionObject2D 的 collision_layer 与
## obstacle_collision_mask 有交集才算障碍物 —— 于是食物（层 4）不会被误判。
## 遍历范围是当前场景根，而不是只看某个固定的障碍物节点，
## 因此以后把墙放到任何节点下面都能被自动发现。
func _collect_obstacle_boxes() -> Array:
	var boxes: Array = []
	var root: Node = get_tree().current_scene
	if root == null:
		root = get_parent()
	if root == null:
		return boxes
	var stack: Array = [root]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		for c in n.get_children():
			stack.push_back(c)
		if not (n is CollisionShape2D) and not (n is CollisionPolygon2D):
			continue
		if (_body_layer(n) & obstacle_collision_mask) == 0:
			continue
		var r: Rect2 = Rect2()
		if n is CollisionShape2D:
			r = _shape_world_rect(n as CollisionShape2D)
		else:
			r = _polygon_world_rect(n as CollisionPolygon2D)
		if r.size.x <= 0.0 and r.size.y <= 0.0:
			# 存在无法量化成包围盒的形状（例如线段）⇒ 放弃剔除，退回「总是做射线」。
			# 宁可多花一点开销，也不能让避障在任何一块障碍面前静默失效。
			return []
		boxes.append(r)
	return boxes

## 碰撞形状自身没有碰撞层，层定义在 CollisionObject2D 上（可能是间接父级）
func _body_layer(n: Node) -> int:
	var p: Node = n.get_parent()
	while p != null:
		if p is CollisionObject2D:
			return (p as CollisionObject2D).collision_layer
		p = p.get_parent()
	return 0

## 碰撞形状的世界 AABB。用 Shape2D.get_rect() 取局部矩形再变换，兼容任意形状子类；
## 四个角点取外接盒，旋转形状会偏大但不会偏小（宁可多检测，不可漏检测）。
func _shape_world_rect(cs: CollisionShape2D) -> Rect2:
	if cs.shape == null:
		return Rect2()
	return _to_world_rect(cs.shape.get_rect(), cs.global_transform)

## 多边形碰撞体的世界 AABB
func _polygon_world_rect(cp: CollisionPolygon2D) -> Rect2:
	var pts: PackedVector2Array = cp.polygon
	if pts.is_empty():
		return Rect2()
	var t: Transform2D = cp.global_transform
	var r := Rect2(t * pts[0], Vector2.ZERO)
	for i in range(1, pts.size()):
		r = r.expand(t * pts[i])
	return r

func _to_world_rect(local: Rect2, t: Transform2D) -> Rect2:
	var a: Vector2 = t * local.position
	var b: Vector2 = t * Vector2(local.end.x, local.position.y)
	var c: Vector2 = t * local.end
	var d: Vector2 = t * Vector2(local.position.x, local.end.y)
	var r := Rect2(a, Vector2.ZERO)
	r = r.expand(b)
	r = r.expand(c)
	r = r.expand(d)
	return r

# 从 BoundaryWalls 的碰撞形状推导内部区域：四道墙的并集向外框，再向内收一个墙厚
func _compute_map_bounds() -> Rect2:
	var fallback := Rect2(Vector2.ZERO, viewport_rect.size)
	var walls = get_node_or_null("../BoundaryWalls")
	if walls == null:
		return fallback
	var outer := Rect2()
	var thickness: float = INF
	var found := false
	for c in walls.get_children():
		if c is CollisionShape2D and c.shape is RectangleShape2D:
			var sz: Vector2 = c.shape.size
			var r := Rect2(c.global_position - sz * 0.5, sz)
			outer = r if not found else outer.merge(r)
			found = true
			# 墙厚 = 最薄的那一边（矩形的短边）
			thickness = minf(thickness, minf(sz.x, sz.y))
	if not found:
		return fallback
	if thickness == INF:
		thickness = 3.0
	# 向内收墙厚，再留 1px（与射线贴墙偏移量一致）
	return outer.grow(-thickness).grow(-1.0)

func spawn_ants():
	if not game_config:
		return

	# 获取巢穴半径
	var nest_radius = 40.0  # 默认值
	if nest_renderer and nest_renderer.has_method("get_inner_radius"):
		nest_radius = nest_renderer.get_inner_radius()

	# 在 for 循环之前获取一次引用（避免每只蚂蚁重复 get_node）
	var world_grid_node = get_node("../WorldGrid")
	# 使用 global_position 而非 position，确保拿到世界坐标（距离检测需要世界坐标对齐）
	var nest_world_pos = nest_position_node.global_position
	# 获取食物世界坐标：现在**只**用于估算下面那个食物群包围盒的临时值
	#（真实值由 _refresh_ant_food_refs 用 FoodManager 算出的包围盒覆盖）。
	# ⚠️ 2026-09-28：原先还会把它注入给每只蚂蚁作 `food_global_position`（蚂蚁据此做
	# 「食物直飞」与「空手返巢」判定）。这两处都已改成不以堆心为参照的写法
	#（逐颗粒吸引 `_food_attraction_target` + 个体记忆 `_food_memory`）⇒ 该字段已从 Ant 删除。
	var food_position_node = get_node("../FoodPosition")
	var food_world_pos = food_position_node.global_position

	# 食物群包围盒：用于蚂蚁任务切换前的快速过滤。
	# 注意不能读 FoodManager.food_bounds —— 同级节点的 _ready 顺序是 AntManager 先于
	# FoodManager，此处读到的是未初始化的空矩形。所以分两步：
	#   1) 这里先按配置估算一个「偏大」的矩形作为首帧的临时值（偏大只影响过滤效率，
	#      不影响正确性；偏小则会让蚂蚁永远切不到返巢状态，所以宁可放大）；
	#   2) _ready() 末尾用 call_deferred 让 FoodManager 先完成 _ready()，
	#      再用它算出的真实包围盒覆盖一次。
	var step: float = 3.0  # FOOD_SIZE(2) + FOOD_SPACING(1)，与 food_manager 保持一致
	var est_r: float = sqrt(float(game_config.food_initial_count) * step * step / PI) * 3.0
	var fb := Rect2(food_world_pos - Vector2(est_r, est_r), Vector2(est_r, est_r) * 2.0)

	# 地图可用区域（只有贴近边界时才可能撞墙）
	var mb: Rect2 = map_bounds
	if mb.size.x <= 0.0 or mb.size.y <= 0.0:
		mb = Rect2(Vector2.ZERO, viewport_rect.size)

	# 生成指定数量的蚂蚁
	for i in range(game_config.initial_ant_count):
		var ant = ant_scene.instantiate()
		ant.game_config = game_config

		# 在巢穴内随机生成位置（圆形区域内均匀分布），并确保在场景内
		var spawn_position = get_valid_spawn_position(nest_radius)
		ant.position = spawn_position
		# 在 add_child 之前传递引用（避免 _ready() 中为 null）
		ant.world_grid = world_grid_node
		ant.nest_global_position = nest_world_pos
		ant.nest_radius = nest_radius
		ant.map_bounds = mb
		ant.food_bounds = fb
		# 障碍物包围盒表 + 碰撞层：蚂蚁据此做射线剔除与射线 mask
		ant.obstacle_boxes = obstacle_boxes
		ant.obstacle_collision_mask = obstacle_collision_mask
		add_child(ant)

	# 延后一帧，等 FoodManager 完成 _ready() 后，用真实包围盒覆盖估算值，并注入管理器引用。
	call_deferred("_refresh_ant_food_refs")

## 用 FoodManager 实际算出的食物群包围盒刷新所有蚂蚁，并把 FoodManager 引用注入给它们。
## 放在 _ready 之后调用（call_deferred），此时 FoodManager.food_bounds 与食物占用位图都已就绪。
## 这样食物数量、间距、位置即使被改动，过滤用的包围盒与「最近一粒」的查询也会自动跟着变，
## 不需要在 AntManager 里复制一份生成算法的常量。
func _refresh_ant_food_refs() -> void:
	# 类型化取节点（`as FoodManager`）而不是 `get("food_bounds")` 的字符串反射：
	# 后者在字段改名后会**静默跳过**刷新（不报错、只是蚂蚁的过滤框悄悄失效）。
	var fm: FoodManager = get_node_or_null("../FoodPosition/FoodManager") as FoodManager
	if fm == null:
		return
	var fb: Rect2 = fm.food_bounds
	var fb_ok: bool = fb.size.x > 0.0 and fb.size.y > 0.0
	for a in get_children():
		if a is Ant:
			# food_manager 无条件注入：逐颗粒吸引与「搬走食物」都依赖它，
			# 即使包围盒尺寸退化也不能让它为 null（否则会静默退回旧的圆心直飞）。
			a.food_manager = fm
			if fb_ok:
				a.food_bounds = fb

func get_valid_spawn_position(nest_radius: float) -> Vector2:
	var spawn_radius = nest_radius * 0.8  # 避免生成在太边缘
	var margin = 20.0  # 边界安全距离

	for _i in range(100):
		var angle = randf() * TAU
		var radius = sqrt(randf()) * spawn_radius
		var random_offset = Vector2(cos(angle), sin(angle)) * radius
		var candidate = nest_position + random_offset

		# 检查是否在视口边界内（留出安全边距）
		if (candidate.x >= viewport_rect.position.x + margin and
			candidate.x <= viewport_rect.end.x - margin and
			candidate.y >= viewport_rect.position.y + margin and
			candidate.y <= viewport_rect.end.y - margin):
			return candidate

	print("警告：找不到有效的蚂蚁生成位置，使用巢穴中心")
	return nest_position
