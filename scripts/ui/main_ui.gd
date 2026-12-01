extends ColorRect

# 主场景脚本
# 蚂蚁模拟器的主控制器

@export var ant_manager: AntManager  # 蚂蚁管理器引用（类型化：见下方 set_world_bounds）
@export var world_grid: WorldGrid  # 世界网格引用
@export var food_manager: FoodManager  # 食物管理器引用
@export var game_config: GameConfig  # 游戏配置引用
@onready var ant_count_label: Label = $Ui/AntCountLabel
@onready var food_count_label: Label = $Ui/FoodCountLabel
@onready var speed_label: Label = get_node_or_null("Ui/SpeedLabel")

## 当前仿真倍速
var sim_speed: int = 1

## 隐藏调试菜单（按 H 开关）。由本脚本在 _ready 中用代码创建，
## 所以不需要往 ui.tscn 里加节点、也不用改场景的 uid。
var debug_menu: DebugMenu

func _ready():
	print("蚂蚁模拟器启动！")
	# 【2026-09-26】冷启动信标（巢穴 + 食物）已全部删除，这里不再给 world_grid 传信标位置。
	# 食物那份原本的作用是「把能发现食物的有效半径从直飞区 150px 扩到 ~180px」，
	# 现已由直飞区半径 180px 承担（探针前探的推导与 5 场景 × 8 种子的实测见 world_grid.gd 的说明）。
	# ⚠️ 2026-09-27/28 起食物侧已改为「逐颗粒感知半径 ant_food_sense_radius = 100」，
	#    该参数只剩巢穴侧（含出巢前对个体记忆点的验证），详见 game_config.ant_direct_detect_radius。
	# 信息素场的覆盖范围必须与「蚂蚁实际能走的区域」一致：
	#   - 若按视口尺寸建场，窗口缩放/拉伸设置一变，网格尺寸就跟着变；
	#   - headless 下视口甚至可能返回与实际墙体不符的尺寸（实测出现过 2560×2560
	#     而真实地图只有 2560×1600），于是场比地图高一截、多出来的那部分永远是空的，
	#     白白增加衰减与绘制的遍历成本。
	# AntManager 从边界墙碰撞形状推导出的 map_bounds 才是权威值（AntManager 是
	# WorldGrid 的后继兄弟节点，其 _ready() 早于本节点执行，此时 map_bounds 已就绪）。
	# ⚠️ 旧写法 `ant_manager.get("map_bounds") != null` 是**无效检查**：map_bounds 是
	#    Rect2 值类型，永不为 null；而字符串反射在字段改名后会静默跳过（不报错，只是
	#    信息素场悄悄退化成视口尺寸 —— 正是下面这段注释想要避免的那种失败）。
	#    现改为类型化属性访问：字段改名会直接在编译期被发现。
	if ant_manager:
		world_grid.set_world_bounds(ant_manager.map_bounds)

	# 仿真倍速：用 Engine.time_scale 实现。
	# 注意 Godot 的语义（已实测确认）：保持每秒 60 个 physics tick 不变，
	# 把 tick 的 delta 放大 time_scale 倍。因此所有「按游戏秒计时」的逻辑
	# 在真实时间里会变成 time_scale 倍频率 —— 这是 4 倍速 CPU 暴涨的机制性原因，
	# 所以信息素相关的热路径必须足够便宜（见 world_grid.gd 的说明）。
	sim_speed = clampi(game_config.sim_speed_default, 1, 8)
	_set_speed(sim_speed)

	# 隐藏调试菜单：自带 CanvasLayer（layer=100，盖在信息素绘制之上），
	# 按键由它自己在 _unhandled_input 里处理 —— 因此下面 _input 里的 1/2/4 逻辑不受影响。
	# ⚠️ game_config 必须在 add_child 之前注入：DebugMenu._ready() 里要回读开关初值。
	# world_grid / food_manager 是「渲染诊断」两个开关要用到的引用（见 debug_menu.gd）。
	debug_menu = DebugMenu.new()
	debug_menu.game_config = game_config
	debug_menu.world_grid = world_grid
	debug_menu.food_manager = food_manager
	add_child(debug_menu)

func _input(event: InputEvent):
	if event is InputEventKey and event.pressed and not event.echo:
		match event.keycode:
			KEY_1:
				_set_speed(1)
			KEY_2:
				_set_speed(2)
			KEY_4:
				_set_speed(4)
			# 【2026-09-28 补】原来只有 1/2/4 三个键，而 sim_speed_default 默认是 1、
			# .tres 又不序列化属性值 ⇒ **8 倍速在运行时根本不可达**（clampi 到 8 也永远取不到 8）。
			# 讨论帧率问题时的关键读数恰好在 8×，所以补上这个键。
			KEY_8:
				_set_speed(8)

func _set_speed(s: int):
	sim_speed = s
	Engine.time_scale = float(s)
	_update_labels()

## 显示当前倍速 / 帧率 / 物理步率（便于判断性能瓶颈）
## 【为什么还要显示「物理 n 步/秒」】（2026-09-28）8 倍速下 `Engine.time_scale` 只放大**每步 delta**、
## **不放大步频** —— 实测每真实秒物理步数 min 8 / 中位 60 / max 69。所以「帧率掉下去」必须区分两种情形：
##   · 物理仍是 ~60 步/秒 ⇒ 慢的是**单步本身**（每帧都在等一个约 4.29ms 的物理步）；
##   · 物理掉到接近 8 步/秒 ⇒ 帧率已经太低，**物理被 `max_physics_steps_per_frame`(默认 8) 限流**。
## 只有「帧率」一个数时这两种情形无法区分（用户此前报的数字就落在这个盲区里）。
##
## 【为什么还要显示「步长」】（2026-09-28 补）步频与步长是**两个独立的量**，只有成对看才能
## 确定倍速到底改了什么：
##   · 只放大 delta：`物理 60 步/秒　步长 0.1333`（= 8/60）；
##   · 放大步频：`物理 480 步/秒　步长 0.0167`（= 1/60）。
## 两种实现下「游戏时间推进速度」完全一样（都是 8 游戏秒/真实秒），但 CPU 代价差 3~5 倍
## （每真实秒的物理步数差 8 倍，而每步都有一笔与 delta 无关的固定开销），所以这是分辨成本模型的
## 关键读数。纯读数，不碰任何仿真状态。
##
## 【为什么要把引擎原始旋钮也读出来】（2026-09-28 再补）
## 编辑器 GameView 面板自带「Speed State（改变游戏速度）」菜单（引擎二进制内可见
## `GameView::_speed_state_menu_pressed` / `_reset_time_scales` / 协议消息 `scene:speed_changed`），
## 它与本脚本的 1/2/4/8 键**不一定同一种实现**：本脚本只写 `Engine.time_scale`，
## 编辑器那条路可能**同时**写 `Engine.physics_ticks_per_second`（加密步频、delta 保持不变）。
## 只靠「物理步/秒 + 步长」两个数无法区分下面两种情形：
##   · 真的 480 步/秒、delta 1/60（引擎原始旋钮 tick=480）；
##   · 旧版显示代码把倍速乘进速率（读数虚高 8 倍，引擎其实 tick=60）。
## 所以把 `Engine.time_scale` 与 `Engine.physics_ticks_per_second` 原样读出来 + 由「收到的 delta 之和」
## 反算「游戏秒/真实秒」——三者互相印证，一眼即可定案。
var _label_timer_ms: int = 0
var _last_ant_text: String = ""
var _last_food_text: String = ""
var _last_fps_text: String = ""
var _phys_prev: int = 0
var _phys_rate: int = 0
var _phys_delta_sum: float = 0.0
var _phys_steps: int = 0
var _phys_step_len: float = 0.0
## 游戏秒 / 真实秒（由本窗口收到的 delta 之和反算）——与倍速实现方式无关的硬读数。
var _game_rate: float = 0.0

## 只累加本节点收到的物理步 delta —— 不读不写任何仿真状态，纯观测。
func _physics_process(delta: float) -> void:
	_phys_delta_sum += delta
	_phys_steps += 1

func _update_labels(dt_ms: int = 0):
	if speed_label:
		var fps: float = Engine.get_frames_per_second()
		# 物理步率 = 两次刷新之间新增的物理帧数 / 墙钟耗时。
		# ⚠️ 同样不能用累加 delta —— delta 被 time_scale 放大，8 倍速下会高估 8 倍。
		var pf: int = Engine.get_physics_frames()
		var steps: int = _phys_steps
		var dsum: float = _phys_delta_sum
		_phys_steps = 0
		_phys_delta_sum = 0.0
		if dt_ms > 0:
			_phys_rate = int(round(float(pf - _phys_prev) * 1000.0 / float(dt_ms)))
			# 游戏时间推进率 = 本窗口收到的 delta 之和 / 真实耗时。
			# ⚠️ 这里用累加 delta 是**故意**的（与上面「不能用累加 delta 算步率」相反）：
			#    步率要的是物理步数，而「游戏秒/真实秒」要的正是被 time_scale 放大后的时间量。
			_game_rate = dsum * 1000.0 / float(dt_ms)
			if steps > 0:
				_phys_step_len = dsum / float(steps)
		_phys_prev = pf
		var t: String = "倍速 %dx (按 1/2/4/8 切换)   帧率 %d   物理 %d 步/秒   步长 %.4f 游戏秒   游戏 %.2fx   [引擎 scale %.2f · tick %d]" \
			% [sim_speed, int(fps), _phys_rate, _phys_step_len, _game_rate,
				Engine.time_scale, Engine.physics_ticks_per_second]
		if t != _last_fps_text:
			_last_fps_text = t
			speed_label.text = t

## 【2026-09-27 性能修复】原实现每帧都 `label.text = "…%d"`，有两个代价：
##   ① `%` 会新建 String；即便 Godot 的 set_text 对相同文本会早退，
##      每帧两次 Variant 调用 + 两次字符串格式化仍是纯浪费。
##   ② 更贵的是**文本真变的时候**：Label.set_text → 重新整形 + minimum_size_changed →
##      容器重排。搬空期食物计数每帧都在变 ⇒ 实测 `_process` 耗时从 0.15ms/秒 跳到 3.7ms/秒（25×）。
##   现在改成「先比较、变了才写」，代价与计数变化频率成正比、与帧率无关。
##   纯显示层改动，不碰任何仿真状态。
func _process(_delta):
	update_ant_count()
	update_food_count()
	# 倍速/帧率文字按**真实时间**刷新（每 0.25s）。
	# ⚠️ 不能用累加 delta：delta 被 Engine.time_scale 放大，8 倍速下会变成每 0.031 真实秒刷新一次
	#    （= 8 倍频率、8 倍字体整形开销）。用墙钟才能与倍速解耦。
	var now: int = Time.get_ticks_msec()
	var elapsed: int = now - _label_timer_ms
	if elapsed >= 250:
		_label_timer_ms = now
		_update_labels(elapsed)

func update_ant_count():
	if ant_manager and ant_count_label:
		var count = ant_manager.get_child_count()
		var t: String = "蚂蚁数量: %d" % count
		if t != _last_ant_text:
			_last_ant_text = t
			ant_count_label.text = t

func update_food_count():
	if food_manager and food_count_label:
		var count = food_manager.get_child_count()
		var t: String = "食物数量: %d" % count
		if t != _last_food_text:
			_last_food_text = t
			food_count_label.text = t
