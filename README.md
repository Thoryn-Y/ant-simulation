# Ant Simulation · 双通道信息素蚁群觅食模拟

一个用 **Godot 4.6 / GDScript** 实现的多智能体蚁群模拟器：100 只蚂蚁在带障碍的地图上觅食，仅依靠**两种局部信息素**（`TO_HOME` / `TO_FOOD`）与个体记忆协作，让路径在数百游戏秒内自行收敛到接近最短的那条。

> **English**: A pheromone-based ant colony simulation built with Godot 4.6. Two separate pheromone channels (nest-ward and food-ward) plus per-ant food memory produce emergent near-shortest-path convergence on obstacle maps — with no global pathfinding, no map-wide visibility, and no hard-coded route.

![Godot](https://img.shields.io/badge/Godot-4.6-478cbf?logo=godotengine&logoColor=white)
![Language](https://img.shields.io/badge/Language-GDScript-355570)
![License](https://img.shields.io/badge/License-MIT-green)

![双通道信息素在无障碍地图上形成的觅食路径](docs/open-map-demo.png)

*无障碍地图运行中（8 倍速）：左侧红圆为巢穴，右下绿圆为食物堆；琥珀色主干是两条通道重叠后的高浓度区域，零散的绿点来自尚未收敛的探索个体。*

---

## 目录

- [核心思路](#核心思路)
- [快速开始](#快速开始)
- [操作与读数](#操作与读数)
- [测试地图](#测试地图)
- [机制细节](#机制细节)
- [关键参数](#关键参数)
- [实测结果](#实测结果)
- [项目结构](#项目结构)
- [设计取舍与已知局限](#设计取舍与已知局限)
- [参考与致谢](#参考与致谢)
- [许可证](#许可证)

---

## 核心思路

经典蚁群算法（ACO）把"信息素"当成一张全局浓度表。本项目把它拆成**两条方向相反、互不干扰的通道**，并让每只蚂蚁自己承担一部分"记忆"职责：

| 通道 | 由谁沉积 | 被谁感知 | 语义 |
|---|---|---|---|
| `TO_HOME` | 离巢觅食中的蚂蚁 | 正在返巢的蚂蚁 | "这条走廊的走向能把我带回家" |
| `TO_FOOD` | 已找到食物、正在返巢的蚂蚁 | 正在觅食的蚂蚁 | "这条路上出现过食物" |

这是**交叉沉积 / 交叉感知**结构：每只蚂蚁沉积的通道，恰好是它自己**不**感知的那一条，因此两条通道各自形成独立的闭环，不会自我强化成同一条"单行道"。

两条通道使用**同一套物理规则**（按行进距离衰减的储量、逐格沉积、全局蒸发），但浓度场彼此独立，颜色也分开显示（红 = `TO_HOME`，绿 = `TO_FOOD`，重叠处为琥珀色）。

设计上刻意遵守三条约束，以保证"收敛"是**涌现**出来的而不是算出来的：

1. **没有全局寻路**：代码里不存在 A\*、Dijkstra 或任何以地图为输入的路径规划；蚂蚁只知道脚下与前方一小片区域的信息素浓度。
2. **没有上帝视角**：出巢方向来自该蚂蚁**自己的**食物记忆 `_food_memory`（上一次真正碰到食物的位置），而不是"全局离食物堆最近的那一点"。记忆点在出巢那一刻会被验证，失效即遗忘。
3. **只有局部感知**：食物感知半径 100 px（逐颗粒）、信息素探针半径 20 px、触角 25 px。

---

## 快速开始

**前置条件**：Godot **4.6**（标准版即可，无需 .NET）。

```bash
git clone https://github.com/Thoryn-Y/ant-simulation.git
cd ant-simulation
# 首次打开：让 Godot 生成 .godot/ 导入缓存
godot --path . --import
# 运行（默认场景 scenes/main/main.tscn）
godot --path .
```

也可以直接用 Godot 编辑器打开 `project.godot`，按 <kbd>F5</kbd>。

**无头运行**（用于批量实验，无渲染、速度更快）：

```bash
# 18000 帧 ≈ 300 游戏秒（--fixed-fps 60 固定步长，保证可复现）
godot --headless --path . --fixed-fps 60 --quit-after 18000
```

> ⚠️ 无头模式下 `_draw()` 只写入底层缓冲、不产生实际绘制，因此**看不到画面**；需要画面请用窗口模式。

---

## 操作与读数

| 按键 | 作用 |
|---|---|
| <kbd>1</kbd> <kbd>2</kbd> <kbd>4</kbd> <kbd>8</kbd> | 设置仿真倍速（`Engine.time_scale`） |
| <kbd>H</kbd> | 打开/关闭调试菜单 |

调试菜单内含：食物搬运、信息素显示、食物显示、垂直同步、限帧 120。

屏幕顶部读数：

```
倍速 8x (按 1/2/4/8 切换)   帧率 F   物理 S 步/秒   步长 D 游戏秒   游戏 G x   [引擎 scale · tick]
```

- `游戏 G x` 是由窗口实际收到的 `delta` 之和反算出的"游戏秒/真实秒"，与倍速的实现方式无关，是判断"倍速是否真的生效"的硬读数；
- `物理 S 步/秒` 与 `步长 D` 必须成对看：脚本倍速只放大步长（`60 / 0.1333`），而编辑器 GameView 的 Speed State 放大步频（`480 / 0.0167`）。两者游戏时间推进速度相同，但 CPU 代价差 2～3 倍。

---

## 测试地图

五张地图共用同一套实体与参数，只叠不同的静态墙体（墙 = `StaticBody2D` + `Polygon2D` 视觉）：

| 场景 | 文件 | 墙体结构 | 考察点 |
|---|---|---|---|
| 无障碍 | `scenes/main/main.tscn` | 仅四周边界 | 基线收敛速度 |
| 软绕行 | `scenes/main/main_soft.tscn` | 单段 24×900 短墙（x=1200） | 可短距离绕过时的路径选择 |
| 硬绕行 | `scenes/main/main_detour.tscn` | 单段 24×1450 长墙（x=1200，近乎纵贯地图） | 长距离绕行是否稳定 |
| 双洞 | `scenes/main/main_wall.tscn` | 同一 x 上三段墙，形成**两个等宽缺口**（但绕行距离一短一长） | 蚁群能否集中走短缺口（`top_share`） |
| 三墙迷宫 | `scenes/main/main_maze.tscn` | 三段交错墙（x = 900 / 1350 / 1800） | 复杂拓扑下的收敛能力 |

巢穴位于 `(300, 200)`，食物堆中心位于 `(2000, 1000)`，直线距离约 1878 px —— 相当于信息素有效长度（4000 px）的一半，保证单程可以靠自身储量留下完整痕迹。

---

## 机制细节

### 1. 按距离衰减的信息素储量

每只蚂蚁出巢时携带 `initial_strength = 32` 的储量，**按已行进距离**扣除 `0.008 /px`：

```
s(d) = 32 - 0.008 · d          ⇒   有效长度 R = 4000 px
```

选"按距离"而非"按时间"是刻意的：按时间衰减会随倍速与绕路长度漂移，导致大地图上蚂蚁还没走到食物就把储量耗尽、一格痕迹都留不下。

### 2. 沉积与蒸发

- 沉积：每 `0.3` 游戏秒在当前位置落一滴，核半径 1 格（格边长 5 px），轨迹宽度约 15 px；
- 蒸发：整场按约每秒 3% 的系数乘性衰减，低于清理阈值 `3.0` 的格子被移出活跃表（衰减只遍历活跃格子，不做全场扫描）。

### 3. 方向决策：候选采样 + 轮盘赌

每 `0.2` 游戏秒，蚂蚁以当前朝向为中心生成 **15 个候选方向**（半张角 90°），对每个候选：

```
w_i = ( Σ 探针盘内浓度 )^2 · exp( -κ · (1 - cos Δθ_i) )
```

探针取候选方向前方 60 px、半径 20 px 的圆盘；`κ = 1` 是"直行先验"（运动持续性）。若所有候选权重为 0（周围没有信息素），返回空值，蚂蚁继续按自身朝向 + 随机微扰前进——这正是**探索**的来源。

随后在累计权重轴上取一个均匀随机点做轮盘赌，得到本步目标点。**没有"取最大值"这一步**：最强方向只是更容易被抽中，不是必然被选中。

### 4. 任务状态机

`SEEKING_FOOD` → 碰到食物（`intersect_shape`，半径 4 px 的圆）→ 记录 `_food_memory` → `RETURNING_HOME` → 进入巢穴判定圈（半径 50 px）→ 若此时食物堆已被搬空且记忆点无效，则遗忘记忆并随机出巢，否则朝记忆点出发。

### 5. 返程路线记忆

复杂地形上，只靠信息素会让返程蚁被墙顶死。因此返程时按 60 px 间隔记录本趟路点（上限 600 点），回家途中沿这些点**逆序**回溯，权重 200（远大于信息素转向力 50），并叠加信息素力做微调。这是三墙迷宫从"基本回不来"变成 80% 左右的关键机制。

### 6. 避障

双触角（前向 25 px、左右各 ±30°）配合持续避障力与撞墙转向，墙体碰撞层为 2、食物为 4，蚂蚁本体半径 4 px。

---

## 关键参数

全部参数集中在 `config/game_config.tres`（`GameConfig` 资源），可在编辑器的 Inspector 中调整；脚本侧的默认值见 `scripts/config/game_config.gd` 的 `@export` 声明与注释。

| 参数 | 默认值 | 含义 |
|---|---|---|
| `initial_ant_count` | 100 | 蚂蚁数量 |
| `food_initial_count` | 2000 | 食物颗粒数（2×2 px，格距 3 px，堆半径约 75.5 px） |
| `ant_speed` / `acceleration` | 87.5 / 75 | 速度与加速度（px/s、px/s²）；⚠️ 提高加速度会显著破坏路径选择 |
| `pheromone_initial_strength` | 32 | 单趟储量 |
| `pheromone_strength_decay_per_px` | 0.008 | 每像素扣除量 ⇒ R = 4000 px |
| `pheromone_decay_per_sec` | 0.03 | 场的全局蒸发率 |
| `pheromone_clean_threshold` | 3.0 | 低于该浓度从活跃表移除 |
| `pheromone_drop_interval` | 0.3 | 沉积间隔（游戏秒） |
| `pheromone_deposit_kernel_radius` | 1 | 沉积核半径（格） |
| `pheromone_direction_update_interval` | 0.2 | 方向重估间隔（游戏秒） |
| `pheromone_choice_candidates` | 15 | 候选方向数 |
| `pheromone_choice_spread_deg` | 90 | 候选半张角（度） |
| `pheromone_choice_look_ahead` / `probe_radius` | 60 / 20 | 探针距离与半径（px） |
| `pheromone_sensor_weight_power` | 2.0 | 权重幂次 |
| `pheromone_heading_prior` | 1.0 | 直行先验 κ |
| `ant_food_sense_radius` | 100 | 逐颗粒食物感知半径（切比雪夫） |
| `ant_direct_detect_radius` | 180 | 巢穴侧直飞/记忆验证半径 |
| `ant_reorient_prob_per_sec` | 0.02 | 随机换向事件速率（占空比约 1.6%） |
| `ant_route_memory_*` | 开 / 60 / 600 / 40 / 200 | 返程路线记忆（间距 / 上限 / 到达半径 / 强度） |
| `ant_retreat_distance_multiple` | 8.0 | 空走多少倍 R 后放弃（安全网；调小会显著降低吞吐，**1.0 会让迷宫直接锁死**） |
| `food_carry_enabled` | `false` | 是否真的搬走食物（关闭 = 历史基线行为） |

---

## 实测结果

口径：**600 游戏秒**、每图 **3 个固定随机种子**、默认参数（`ant_speed = 87.5`）、无头播放。指标为成功返巢的行程占比（return rate），数值为三个种子各自的结果。

| 地图 | 种子 1 | 种子 2 | 种子 3 | 均值 |
|---|---|---|---|---|
| 无障碍 | 94.8% | 95.7% | 96.0% | 95.5% |
| 双洞 | 90.8% | 93.0% | 93.2% | 91.3% |
| 软绕行 | 94.3% | 90.9% | 95.3% | 93.5% |
| 硬绕行 | 90.3% | 90.7% | 90.8% | 90.6% |
| 三墙迷宫 | 81.0% | 75.4% | 83.8% | 80.1% |

几点说明：

- **混沌系统的判读纪律**：同一份代码换种子的结果跨度可达数十个百分点（如迷宫 75～84%），因此单次差异不能当作回归证据；本项目的惯例是同时看 6～8 个种子。
- **迷宫不能只看回巢率**：复杂地图里"成功返回"的分母本身会塌陷（大量蚂蚁根本没走到食物），因此该场景的强弱应以**返巢次数绝对值**判定；上表百分比仅用于同场景的横向对照。
- **"找到食物的行程数"不可用作强弱指标**：路径选择对初始条件极其敏感，微小的罗盘角度差异（≤1°）就能让单种子的拾取数变化两三百次。真正稳定的指标是收敛率。

---

## 项目结构

```
ant-simulation/
├── project.godot               # 引擎配置（2560×1600、Forward+、主场景）
├── config/
│   └── game_config.tres        # GameConfig 资源（全部可调参数）
├── scenes/
│   ├── main/                   # 主场景 + 五张测试地图
│   ├── ant/ant.tscn            # 蚂蚁预制体
│   ├── food/food.tscn          # 食物颗粒预制体
│   └── ui/ui.tscn              # 屏幕上层面板
├── scripts/
│   ├── config/game_config.gd   # 参数定义与逐项注释（含实测依据）
│   ├── core/
│   │   ├── world_grid.gd       # 信息素场：沉积 / 蒸发 / 方向采样 / 绘制
│   │   ├── ant_manager.gd      # 生成蚂蚁、从边界墙推导地图范围
│   │   ├── food_manager.gd     # 食物生成与"最近食物"双通道查询
│   │   └── nest_renderer.gd    # 巢穴绘制
│   ├── entities/
│   │   ├── ant.gd              # 蚂蚁：感知、转向、任务状态机、路线记忆
│   │   └── food.gd
│   ├── ui/
│   │   ├── main_ui.gd          # 读数与倍速切换
│   │   └── debug_menu.gd       # 按 H 打开的调试菜单
│   └── utils/math_utils.gd
└── assets/                     # 蚂蚁贴图等
```

`WorldGrid` 是性能热点：地图按 **5 px/格**离散（约 512×320 格），两条通道各存一个浮点浓度数组，绘制与仿真分离（显示层每 250 ms 重绘一次，最多 4 Hz）。

---

## 设计取舍与已知局限

- **网格分辨率 5 px 是硬约束**：分辨率再细，感知与沉积的遍历成本会按面积平方上升；再粗则轨迹无法区分相邻走廊。
- **返程路线记忆是"笨办法"**：它靠记录本趟走过的点绕开复杂地形，本质上是局部记忆而非地图理解，点数上限 600 意味着超长路线会被截断（对 2560×1600 地图够用）。
- **迷宫类地图仍然是弱项**（约 80%，低于无障碍的 95%）：三墙迷宫需要"先远离目标再接近"的迂回，而当前的方向决策只向前方 ±90° 采样，无法主动做退让决定。
- **搬运模式默认关闭**：开启后食物会被真正移除，系统离开稳态，性能与行为都会变化（同一时刻的开销可比稳态高 15～20%），因此只作为可选实验。
- **没有做多线程/计算着色器优化**：8 倍速（步频模式，480 步/秒）下 100 只蚂蚁的物理吞吐约 300 步/秒；不同机器的绝对帧率差异可达 2～4 倍。

---

## 参考与致谢

设计阶段横向阅读了以下开源蚁群模拟项目。本项目为 **GDScript 独立实现**，未包含它们的源代码；下列关联均在「机制与参数」层面：

| 项目 | 语言 | 许可 | 与本项目的关系 |
|---|---|---|---|
| [johnBuffer/AntSimulator](https://github.com/johnBuffer/AntSimulator) | C++ | MIT | 个体随机偏离系数（`liberty_coef`）、储量耗尽的保底投放与超时返航思路——后两者实测对本项目无效，已关闭 |
| [piXelicidio/locas-ants](https://github.com/piXelicidio/locas-ants) | Lua | MIT | 位置记忆队列 → 本项目的「返程路线记忆」，是复杂地形上唯一有效的机制 |
| [bones-ai/rust-ants-colony-simulation](https://github.com/bones-ai/rust-ants-colony-simulation) | Rust | 未声明 | 随机转向系数的取值区间；直飞半径的量级参照 |
| [StrandedKitty/ants-simulation](https://github.com/StrandedKitty/ants-simulation) | TypeScript | MIT | 对照参考：信息素储量与栅格密度的实现方式 |
| [SebLague/Ant-Simulation](https://github.com/SebLague/Ant-Simulation) | C# / Unity | GPL-3.0 | 对照参考，未使用其代码 |
| [riiswa/colony-ant-simulator](https://github.com/riiswa/colony-ant-simulator) | Python | GPL-3.0 | 对照参考，未使用其代码 |

一个共同点值得一提：这些项目多数依靠「已知目标就直冲」「预计算墙距场」「永久灯塔」「上千只蚂蚁」等外部辅助把难度抹平；本项目刻意不采用这些手段，代价是路径收敛更慢，换来的是每一步决策都能归因到局部信息素与个体记忆，没有隐藏的地图知识。

---

## 许可证

本项目采用 [MIT License](LICENSE)。
