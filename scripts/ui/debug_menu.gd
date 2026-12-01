extends CanvasLayer
class_name DebugMenu

# ============================== 隐藏调试菜单 ==============================
# 默认隐藏；按 TOGGLE_KEY（默认 H）切换显隐。按键在 _unhandled_input 里自行处理，
# 因此 main_ui **不需要知道这个键** —— 既有的 1 / 2 / 4 倍速逻辑一行都不用动。
#
# 【为什么用代码搭 UI，而不是往 ui.tscn 里加节点】
# 菜单结构简单、又明确要「以后再往里加选项」，用代码搭可以：
#   ① 避开手改 .tscn 时弄错 uid / 节点路径（本项目已踩过「复制场景必须换 uid」的坑）；
#   ② 把「菜单里有哪些选项」集中在这一个文件里 —— 加一个选项 = 加一段代码。
#
# 【怎么加新选项】在 _build_option_rows() 里照 _add_bool_setting() 的用法继续追加即可。
# 面板是 VBoxContainer + 一段底部弹性空白，加多少行都不会把布局挤坏（这也是「先做大点」的原因）。

## 打开 / 关闭菜单的按键。改这一个常量即可同时改掉绑定与左上角提示文字（提示由它派生）。
const TOGGLE_KEY: Key = KEY_H

# ---------- 外观 / 尺寸：想调整观感，改这一段就够了 ----------
const PANEL_SIZE := Vector2(960.0, 780.0)   # 先做大点：以后还要往里加选项（2026-09-28 加了两行 ⇒ 620→780）
const MARGIN := 30.0                        # 面板内边距
const ROW_GAP := 18                         # 选项块之间的间距
const TITLE_FONT_SIZE := 34
const ROW_FONT_SIZE := 26
const DESC_FONT_SIZE := 20
const HINT_FONT_SIZE := 22
const LABEL_COL_WIDTH := 190.0              # 选项名一列固定宽度 → 几行选项的左端自动对齐
const SWITCH_COL_WIDTH := 150.0             # 拨动开关一列的预留宽度 → 右侧「开 / 关」文字因此对齐
const VALUE_COL_WIDTH := 90.0

## 拨动开关的放大倍数。
## 【为什么需要它】Godot 默认主题里 CheckButton 的拨动图标只有约 30×16px，摆在 960px 宽的
## 面板里显得很小。而这个图标是主题**直接按贴图像素尺寸 draw** 的，没有任何缩放参数
## （CheckButton 没有 icon_max_width 这类口子），所以唯一的放大办法就是把贴图本身换掉 ——
## 见 _apply_switch_zoom()。
## 【为什么 2 倍是安全的】面板是代码搭的、控件也全按主题最小尺寸自动排版，
## 图标一变大，CheckButton 的最小尺寸会跟着变大，VBox/HBox 会自动让出空间，不会挤坏布局。
const SWITCH_ZOOM := 2

## 需要放大的贴图名。用键位探针在真实默认主题上核实过：CheckButton 的开关贴图就叫
## checked / unchecked（另有 _disabled 与 _mirrored 变体）。名字写错不会报错，
## 只会「静默保持原尺寸」，所以务必与探针结果一致。
const SWITCH_ICON_NAMES := [
	"checked", "unchecked", "checked_disabled", "unchecked_disabled",
	"checked_mirrored", "unchecked_mirrored",
	"checked_disabled_mirrored", "unchecked_disabled_mirrored",
]

## 「限帧」开关开启时使用的帧率上限。想要别的上限值（例如 60）只改这一个常量。
## 【为什么加这个开关（2026-09-28 实测结论）】8 倍速下 `Engine.time_scale` 只放大**每步 delta**
## （每物理步 0.1333 游戏秒），物理仍约 60 步/真实秒 —— 但「按游戏时间调度」的工作
## （感知 0.2 游戏秒周期、沉积 0.3 游戏秒周期、每秒衰减）被挤进更少的步里 ⇒ **每步变贵**。
## 同构建同种子无头吞吐反推：1× **0.88ms/步**、8× **4.29ms/步**。
## 而 240Hz 的垂直同步给单帧的预算只有 **4.17ms** ⇒ 任何必须承担一个物理步的帧都会越过截止时刻，
## 帧率于是掉到 120/80/60 这类量化台阶并在台阶间跳动（= 实测的「波动几十到近百、偶尔卡顿」）。
## 把上限压到 120（单帧预算 8.33ms）若波动消失，该假设即被证实；压到 60 则更宽松。
const FPS_CAP := 120

const PANEL_BG := Color(0.07, 0.08, 0.10, 0.94)
const PANEL_BORDER := Color(0.55, 0.62, 0.72, 0.85)
const TEXT_COLOR := Color(0.93, 0.94, 0.96)
const DIM_COLOR := Color(0.62, 0.66, 0.72)
const ON_COLOR := Color(0.55, 0.90, 0.55)     # 「开启」用绿
const OFF_COLOR := Color(0.74, 0.76, 0.80)    # 「关闭」用灰

## 左上角常驻提示的位置：紧接在既有的「蚂蚁数量 / 食物数量 / 倍速」三行之下，不重叠。
const HINT_POSITION := Vector2(10.0, 86.0)

## 由 main_ui 在 add_child 之前注入。与场景里其它节点共用**同一个** GameConfig 实例，
## 所以这里写值 = 蚂蚁那边下一帧立刻读到（无需重启场景）。
var game_config: GameConfig

## 渲染诊断用的两个引用（同样由 main_ui 注入，可为 null）。
## 【为什么把它们放进菜单】真机帧率掉到个位数的主因只可能出现在**渲染侧**，
## 而无头跑测不到渲染（`RENDER_TOTAL_DRAW_CALLS_IN_FRAME` 恒为 0）。
## 于是最省事的归因办法是：给你两个**纯视觉**开关，在真机上一键关掉、看帧率是否恢复 ——
##   「信息素显示」关掉 ⇒ 若帧率恢复，说明代价在信息素场每格一次 draw_rect；
##   「食物显示」  关掉 ⇒ 若帧率恢复，说明代价在 2000 个食物节点（每个一个 ColorRect）。
## 两者都只改可见性/重绘，**不碰任何仿真逻辑**（拾取、信息素都照常）。
var world_grid: WorldGrid
var food_manager: FoodManager

var _menu_root: Control          # 整块菜单（含全屏居中容器），显隐由 toggle() 控制
var _hint: Label                 # 左上角常驻小字提示
var _carry_switch: CheckButton
var _carry_value_label: Label
var _ph_switch: CheckButton
var _ph_value_label: Label
var _food_switch: CheckButton
var _food_value_label: Label
var _vsync_switch: CheckButton
var _vsync_value_label: Label
var _fpscap_switch: CheckButton
var _fpscap_value_label: Label


func _ready() -> void:
	layer = 100                  # 盖在世界网格（信息素绘制）之上
	_build_hint()
	_build_menu()
	_refresh_from_config()


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		if event.keycode == TOGGLE_KEY:
			toggle()
			get_viewport().set_input_as_handled()


## 显隐切换。打开时先从 game_config 回读一次：保证滑动条永远反映真实值
##（值也可能被别处改过，例如在编辑器里直接改 game_config 资源）。
func toggle() -> void:
	_menu_root.visible = not _menu_root.visible
	if _menu_root.visible:
		_refresh_from_config()


func is_open() -> bool:
	return _menu_root.visible


# ------------------------------------------------------------------ UI 搭建

func _build_hint() -> void:
	_hint = Label.new()
	# 提示文字从 TOGGLE_KEY 派生 ⇒ 改按键时提示自动跟着变，不会出现「提示与实际键不符」。
	_hint.text = "按 %s 打开调试菜单" % OS.get_keycode_string(TOGGLE_KEY)
	_hint.add_theme_font_size_override("font_size", HINT_FONT_SIZE)
	_hint.add_theme_color_override("font_color", DIM_COLOR)
	_hint.position = HINT_POSITION
	add_child(_hint)


func _build_menu() -> void:
	# 全屏居中容器：菜单始终居中，且窗口尺寸变化时自动跟随（不必手算锚点偏移）。
	var center := CenterContainer.new()
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	# 本体不接鼠标，否则它会吃掉整屏点击；子节点（面板、滑动条）照常接收。
	center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	center.visible = false
	add_child(center)
	_menu_root = center

	var panel := PanelContainer.new()
	panel.custom_minimum_size = PANEL_SIZE
	panel.add_theme_stylebox_override("panel", _make_panel_style())
	center.add_child(panel)

	var margin := MarginContainer.new()
	for side in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, int(MARGIN))
	panel.add_child(margin)

	var col := VBoxContainer.new()
	col.add_theme_constant_override("separation", ROW_GAP)
	margin.add_child(col)

	var title := Label.new()
	title.text = "调试菜单"
	title.add_theme_font_size_override("font_size", TITLE_FONT_SIZE)
	title.add_theme_color_override("font_color", TEXT_COLOR)
	col.add_child(title)

	col.add_child(HSeparator.new())

	_build_option_rows(col)

	# 弹性空白：把底部提示推到面板最下方，同时保证「以后加选项」时不会被挤变形。
	var spacer := Control.new()
	spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(spacer)

	var footer := Label.new()
	footer.text = "按 %s 关闭" % OS.get_keycode_string(TOGGLE_KEY)
	footer.add_theme_font_size_override("font_size", DESC_FONT_SIZE)
	footer.add_theme_color_override("font_color", DIM_COLOR)
	col.add_child(footer)


## 菜单里的具体选项都加在这里 —— 以后扩充只动这个函数。
func _build_option_rows(parent: VBoxContainer) -> void:
	var carry_row: Array = _add_bool_setting(
		parent,
		"食物搬运",
		"开启后蚂蚁碰到食物会真的把它搬走（食物总数持续下降，直至搬空）")
	_carry_switch = carry_row[0] as CheckButton
	_carry_value_label = carry_row[1] as Label
	_carry_switch.toggled.connect(_on_carry_toggled)

	# ---- 渲染诊断开关（只影响可见性，不碰仿真逻辑）----
	var ph_row: Array = _add_bool_setting(
		parent,
		"信息素显示",
		"关掉可判断帧率瓶颈是否在信息素场绘制（每格一次 draw_rect）。仅影响显示。")
	_ph_switch = ph_row[0] as CheckButton
	_ph_value_label = ph_row[1] as Label
	_ph_switch.toggled.connect(_on_ph_toggled)

	var food_row: Array = _add_bool_setting(
		parent,
		"食物显示",
		"关掉可判断帧率瓶颈是否在 2000 个食物节点。仅影响显示，拾取照常。")
	_food_switch = food_row[0] as CheckButton
	_food_value_label = food_row[1] as Label
	_food_switch.toggled.connect(_on_food_toggled)

	# ---- 呈现节奏（vsync / 限帧）诊断开关：只改引擎的帧调度，不碰仿真逻辑 ----
	# 【为什么这两个开关值得占一行】上面的「渲染诊断」两个开关关掉后帧率纹丝不动
	# （实测图元 −80%、帧率 44→44），说明瓶颈不在渲染。剩下的头号嫌疑是
	# 「8× 的一个物理步 4.29ms 已越过 240Hz 的 4.17ms 单帧预算」（推导见 FPS_CAP）。
	# 要验证它，需要能**放松这个截止时刻**，于是有这两个开关：
	#   「垂直同步」关 ⇒ 完全去掉截止时刻（帧率由 CPU 直接决定）；
	#   「限帧 120」开 ⇒ 保留垂直同步但把预算放宽到 8.33ms（更接近「只看 CPU」的干净对照）。
	var vsync_row: Array = _add_bool_setting(
		parent,
		"垂直同步",
		"关闭即解除显示器刷新率的单帧截止时刻。只改呈现节奏、不碰仿真。若关闭后帧率升到数百，说明波动来自截止时刻。")
	_vsync_switch = vsync_row[0] as CheckButton
	_vsync_value_label = vsync_row[1] as Label
	_vsync_switch.toggled.connect(_on_vsync_toggled)

	var cap_row: Array = _add_bool_setting(
		parent,
		"限帧 %d" % FPS_CAP,
		"开启后把帧率压到 %d（单帧预算 8.33ms）。若此时波动消失，即证实 8 倍速下一个物理步 4.29ms 超过了 240Hz 的 4.17ms 预算。"
			% FPS_CAP)
	_fpscap_switch = cap_row[0] as CheckButton
	_fpscap_value_label = cap_row[1] as Label
	_fpscap_switch.toggled.connect(_on_fpscap_toggled)


## 加一行「开关型」设置：左边选项名、中间一个拨动开关、右边显示开 / 关。
## 返回值：[拨动开关, 右侧数值文字] 两个节点，由调用方负责接信号与回读。
## 【为什么用 CheckButton 而不是 HSlider】CheckButton 就是 Godot 内置的「拨动开关 /
## 滑动开关」，短小紧凑、点一下即切换；原先那条 460px 的长滑动条与「开关」这个语义不符。
## 也不用 CheckBox（方框勾选）—— 拨动开关的「开 / 关」状态一眼可辨，更像设置面板里的样子。
func _add_bool_setting(parent: VBoxContainer, name_text: String, desc_text: String) -> Array:
	var block := VBoxContainer.new()
	block.add_theme_constant_override("separation", 6)
	parent.add_child(block)

	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 18)
	block.add_child(row)

	var name_label := Label.new()
	name_label.text = name_text
	name_label.custom_minimum_size = Vector2(LABEL_COL_WIDTH, 0.0)
	name_label.add_theme_font_size_override("font_size", ROW_FONT_SIZE)
	name_label.add_theme_color_override("font_color", TEXT_COLOR)
	row.add_child(name_label)

	var switch := CheckButton.new()
	# 不抢键盘焦点：本菜单只需鼠标点击操作，否则空格 / 回车会被它吃掉，
	# 还可能和 main_ui 的 1 / 2 / 4 倍速按键抢输入。
	switch.focus_mode = Control.FOCUS_NONE
	switch.custom_minimum_size = Vector2(SWITCH_COL_WIDTH, 0.0)
	switch.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	row.add_child(switch)
	# 必须在 add_child 之后：get_theme_icon 要沿节点链取主题，控件还在树外时取不到默认主题贴图。
	_apply_switch_zoom(switch)

	var value_label := Label.new()
	value_label.custom_minimum_size = Vector2(VALUE_COL_WIDTH, 0.0)
	value_label.add_theme_font_size_override("font_size", ROW_FONT_SIZE)
	row.add_child(value_label)

	var desc := Label.new()
	desc.text = desc_text
	desc.add_theme_font_size_override("font_size", DESC_FONT_SIZE)
	desc.add_theme_color_override("font_color", DIM_COLOR)
	desc.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	block.add_child(desc)

	return [switch, value_label]


## 把拨动开关的开关贴图整体放大 SWITCH_ZOOM 倍。
## 【为什么只能换贴图】CheckButton 是主题**按贴图原始像素尺寸**直接 draw 的，
## 没有任何缩放参数（没有 icon_max_width 这类口子）⇒ 想要更大的开关，只能复制一张放大后的贴图。
## 【为什么要 add_child 之后调用】get_theme_icon() 要沿节点链查主题；控件还在树外时取不到，
## 返回 null。取不到就整体跳过（保持原尺寸），不报错 —— 因此这里对每一步都做了空值判断。
## 【放大用 Lanczos 而不是最近邻】默认主题的开关贴图本身是抗锯齿的，最近邻会把边缘放大成锯齿。
func _apply_switch_zoom(btn: CheckButton) -> void:
	if SWITCH_ZOOM <= 1:
		return
	var z: float = float(SWITCH_ZOOM)
	for icon_name in SWITCH_ICON_NAMES:
		var tex: Texture2D = btn.get_theme_icon(icon_name, "CheckButton")
		if tex == null:
			continue
		var img: Image = tex.get_image()
		if img == null:
			continue
		var w: int = maxi(1, int(round(float(img.get_width()) * z)))
		var h: int = maxi(1, int(round(float(img.get_height()) * z)))
		img.resize(w, h, Image.INTERPOLATE_LANCZOS)
		btn.add_theme_icon_override(icon_name, ImageTexture.create_from_image(img))


func _make_panel_style() -> StyleBoxFlat:
	var sb := StyleBoxFlat.new()
	sb.bg_color = PANEL_BG
	sb.border_color = PANEL_BORDER
	sb.set_border_width_all(3)
	sb.set_corner_radius_all(14)
	return sb


# ------------------------------------------------------------------ 取值联动

func _on_carry_toggled(pressed: bool) -> void:
	if game_config:
		game_config.food_carry_enabled = pressed
	_update_carry_display()


func _update_carry_display() -> void:
	var on: bool = game_config != null and game_config.food_carry_enabled
	_set_value_label(_carry_value_label, on)


## 「信息素显示」：直接改 world_grid.display_enabled 并立刻重绘一次。
## ⚠️ 不去改 game_config.pheromone_display_enabled —— 那个值只在 world_grid._read_config()
##   （启动时）被读一次，运行期改它不会生效，会让人误以为开关坏了。
func _on_ph_toggled(pressed: bool) -> void:
	if world_grid != null:
		world_grid.display_enabled = pressed
		world_grid.queue_redraw()   # 立刻生效，不必等下一个 250ms 重绘周期
	_set_value_label(_ph_value_label, pressed)


## 「食物显示」：Node2D 的 visible 会向下传递给子节点 ⇒ 一行即可关掉 2000 个 ColorRect 的渲染。
## 可见性与物理无关，所以拾取/搬运照常工作。
func _on_food_toggled(pressed: bool) -> void:
	if food_manager != null:
		food_manager.visible = pressed
	_set_value_label(_food_value_label, pressed)


## 「垂直同步」：运行期改 DisplayServer 的垂直同步模式（不做持久化 —— 这是诊断开关，
## 关掉后如果没恢复，用户重启即回到默认开启）。
## ⚠️ 个别平台/驱动**不支持运行期**切换垂直同步，此时这行会**静默失效**。
## 所以本函数设完立刻回读一次，并把「回读值」当作真相显示（见 _refresh_vsync_display）。
func _on_vsync_toggled(pressed: bool) -> void:
	DisplayServer.window_set_vsync_mode(
		DisplayServer.VSYNC_ENABLED if pressed else DisplayServer.VSYNC_DISABLED)
	_refresh_vsync_display()


## 用**实际生效值**（回读）刷新「垂直同步」这一行的右侧文字。
## 【为什么要回读】`window_set_vsync_mode` 在无头/部分驱动下是无操作（本项目实测：
## 无头下设成 DISABLED 后回读仍是 ENABLED）⇒ 只看请求值会给出一个**错的**结论
##（「我关了垂直同步、帧率没变 ⇒ 说明不是垂直同步的问题」）。
## 因此当回读与请求不一致时，直接写「未生效」，让用户一眼看出这个开关没起作用。
func _refresh_vsync_display() -> void:
	if _vsync_value_label == null or _vsync_switch == null:
		return
	var actual: bool = DisplayServer.window_get_vsync_mode() != DisplayServer.VSYNC_DISABLED
	if actual != _vsync_switch.button_pressed:
		_vsync_value_label.text = "未生效"
		_vsync_value_label.add_theme_color_override("font_color", OFF_COLOR)
	else:
		_set_value_label(_vsync_value_label, actual)


## 「限帧 N」：`Engine.max_fps = 0` 表示不限帧（引擎默认值）。
## 与垂直同步同时开启时，两者取更严的那个（本开关的用途就是「保留垂直同步、但把预算放宽」）。
func _on_fpscap_toggled(pressed: bool) -> void:
	Engine.max_fps = FPS_CAP if pressed else 0
	_set_value_label(_fpscap_value_label, pressed)


func _set_value_label(label: Label, on: bool) -> void:
	if label == null:
		return
	label.text = "开启" if on else "关闭"
	label.add_theme_color_override("font_color", ON_COLOR if on else OFF_COLOR)


## 打开菜单时从各处的真实状态回读并刷新控件。
## 用 set_pressed_no_signal 避免「回读 → 触发信号 → 再回读」的空转。
## 每个控件各自判空：game_config 缺失不应该连带让两个渲染开关也失去同步。
func _refresh_from_config() -> void:
	if _carry_switch != null and game_config != null:
		_carry_switch.set_pressed_no_signal(game_config.food_carry_enabled)
		_update_carry_display()
	if _ph_switch != null and world_grid != null:
		_ph_switch.set_pressed_no_signal(world_grid.display_enabled)
		_set_value_label(_ph_value_label, world_grid.display_enabled)
	if _food_switch != null and food_manager != null:
		_food_switch.set_pressed_no_signal(food_manager.visible)
		_set_value_label(_food_value_label, food_manager.visible)
	# 呈现节奏两项：不做持久化，直接把开关拨到**引擎当前的真实状态**。
	# 这样即使中途有别处改过（或某次切换静默失效），打开菜单看到的也永远是真话。
	if _vsync_switch != null:
		var vs_on: bool = DisplayServer.window_get_vsync_mode() != DisplayServer.VSYNC_DISABLED
		_vsync_switch.set_pressed_no_signal(vs_on)
		_set_value_label(_vsync_value_label, vs_on)
	if _fpscap_switch != null:
		var cap_on: bool = Engine.max_fps > 0
		_fpscap_switch.set_pressed_no_signal(cap_on)
		_set_value_label(_fpscap_value_label, cap_on)
