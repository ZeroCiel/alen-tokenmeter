# AutoClaw 自定义模型商 · 整理清单

**用途**: AutoClaw「自定义模型商」页(模型选择器 → 自定义模型/自定义 API)的整理底稿——谁在烧积分、谁是必失败废线路、谁从没被调用过、谁该留。也是【3 天一轮分析】任务的比对基线(每轮会刷新本文件并标出增量)。

统计时间: **2026-12-07 22:33 (UTC+8)** · 基线轮

数据来源:
- AutoClaw 模型清单: 应用内模型连接表(provider=`custom`,共 30 条连接)
- 消耗/失败: `logs/model-token-usage.log` 全量聚合
- 积分口径: 本机台账 `tokens/TOKENS.json`

---

## 一、说明:两种 provider

| provider | 含义 | 是否烧你的积分 |
|---|---|---|
| `custom` | 你自己在 AutoClaw 里加的「自定义模型商」(各家中转/云网关) | 是 |
| `zwork-managed` | AutoClaw 官方托管模型(zai_auto / zai_glm-5.3-flash 等) | 走平台额度 |

下面只整理 `custom` 那 30 条。

---

## 二、在用模型(日志有记录,共 10 个)

| 模型 | 请求 | 总 token | 失败 | 失败率 | 判定 |
|---|---|---|---|---|---|
| Qwen/Qwen3.8-Flash-Next | 510 | **14.13 亿** | 262 | **51%** | ⚠️ 烧积分大户,建议降权 |
| auto(自动路由) | 1241 | **6.69 亿** | 113 | 9% | ✅ 保留(主力) |
| deepseek-v4-flash | 267 | **2.59 亿** | 55 | 21% | ✅ 保留 |
| glm-4-flash | 34 | 476 万 | 30 | **88%** | ❌ 基本失败,建议下线 |
| deepseek-v4.1-flash-1017 | 6 | 175 万 | 1 | 17% | ✅ 保留(瑞智熊年卡) |
| deepseek-v4-pro | 6 | 0 | 6 | **100%** | ❌ 废线路 |
| GLM-5.3 | 23 | 0 | 23 | **100%** | ❌ 废线路 |
| GLM-5.3-Flash | 38 | 0 | 38 | **100%** | ❌ 废线路 |
| deepseek-v4.1-flash | 32 | 0 | 32 | **100%** | ❌ 废线路(旧 MOMA,已废弃) |
| MiMo-V2.6-Flash | 20 | 0 | 20 | **100%** | ❌ 废线路 |

**要点**:`Qwen/Qwen3.8-Flash-Next` 一次吃掉 14.13 亿 token(全场最多,是第 2 名的 2 倍多)且一半调用失败——这就是「积分不够」的主因。

---

## 三、列表里但从未调用过的模型(20 个)

上线过、日志里 0 次请求。分两种:

### 3.1 付费中转系(留着占位,建议核对是否还要)

| 模型 | 说明 |
|---|---|
| deepseek-ai/DeepSeek-V4.1-Flash-1017 | 与 deepseek-v4.1-flash-1017 同名不同写法(魔搭/瑞智熊命名),疑似重复 |
| deepseek-v4.1-flash-1017 | 与上一行重复,与在用那条重名 |
| deepseek-flash | 别名,疑似重复 |
| deepseek-v3.2 | 旧版,可用档 |
| GLM-5.3-Flash(第 2 条连接) | 与在用那条重复配置 |

### 3.2 opencode-zen 免费模型(12 个,不烧积分,可留)

beam-free / big-pickle / deepseek-v4.1-flash-free / flint-40b-free / iceman-free / longcat-2.5-free / mimo-v2.6-flash-free / minimax-m3.1-flash-free / nemotron-3.5-lightning-free / nemotron-3.5-super-vl-free

### 3.3 其他未调用

Gemma-4-31B-IT / Hy4-flash / MiniCPM-V-4.7-35B-A3B / Qwen/Qwen3.8-27B / Qwen3.8-27B(两条重名)

> 用途: 这 20 条不是「坏」,只是从没被选中过。它们会让模型选择器变长、让 `auto` 路由多试错。整理时可留免费 zen + 保留 1~2 个备用,其余删掉。

---

## 四、整理动作清单

### 立刻做(应用内手动删)
用途: 让选择器干净、减少 auto 路由试错。
1. 删 5 个 100% 失败废线路:`deepseek-v4-pro`、`GLM-5.3`、`GLM-5.3-Flash`(失败那条)、`deepseek-v4.1-flash`(旧 MOMA)、`MiMo-V2.6-Flash`
2. 删重复配置:`deepseek-ai/DeepSeek-V4.1-Flash-1017`、`deepseek-flash`、`Qwen3.8-27B`(与 `Qwen/Qwen3.8-27B` 重名)、第二个 `GLM-5.3-Flash`

### 降权
用途: 阻止它继续吃掉积分。
3. `Qwen/Qwen3.8-Flash-Next` —— 14.13 亿 token/51% 失败,在自定义模型商里把它调到最后或直接删,`auto` 路由别再选它。

### 保留
用途: 日常干活的主力。
4. `auto`、`deepseek-v4-flash`、`deepseek-v4.1-flash-1017`(瑞智熊)

### 特别提醒
用途: 避免积分耗尽却无提示。
5. **瑞智熊(ai.cyai.asia)**: 年卡 1500 万 token,2026-12-06 ~ 2027-12-06,**后台看不到剩余积分**。只作手动备用,不进自动路由;要用时手动指定 `deepseek-v4.1-flash-1017`,用完自己估量。

---

## 五、本机 opencode 侧同步状态(非 AutoClaw)

| 项 | 状态 |
|---|---|
| provider `ruizhixiong` | active,`deepseek-v4.1-flash-1017`,实测 200 |
| 重复 provider `cyai` | 已于 2026-12-07 删除(与 ruizhixiong 同一 key/网关/模型) |
| `moma-deepseek` | 已废弃(402 无套餐),旧 4.1-flash 线路并入瑞智熊 |

---

## 六、本轮增量

基线轮,无增量。下一轮(3 天后)起,本文件会追加「本轮新增请求 / 新增 token / 新失败模型」对照。

*维护: 定时任务「AutoClaw自定义模型商·3天一轮分析」自动刷新;手动改动请同步更新本文件。*
