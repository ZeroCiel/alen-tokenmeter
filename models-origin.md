# 额度条模型「由来」链接表（用途：额度条里每个模型旁边点「由来」，**直接打开这张表的对应小节**；每节写明这个模型是什么、从哪条线来、官方出处链接、额度规矩、本机探活）

生成：2026-12-13 · 由 TokenMeter.ps1 的 `Show-ModelOrigin` 调起浏览器打开 `models-origin.md#<模型名 slug>`
维护：模型改名/换线时同步改本文；TokenMeter 里 `#region MODEL-ORIGIN-TABLE` 的映射只是查 slug，正文真相以本文为准。

---

<a id="autoclaw"></a>
## AutoClaw · auto（Auto 链）
- **是什么**：智谱 AutoClaw 桌面应用自带的「Auto 最高」自动选路，后台真实模型名在日志里就是 `auto`（provider `custom`），由云端路由决定具体落到哪个模型。
- **官方出处**：[AutoClaw / 智谱开放平台](https://open.bigmodel.cn/)；ZCode 积分接口所属服务：[zcode.z.ai](https://zcode.z.ai/)
- **额度**：积分制（会话积分）。余额接口 `https://zcode.z.ai/api/v1/zcode-plan/billing/balance` 需应用内登录态，本机 `~/.zcode/v2/credentials.json` 为加密存储（enc:v2），无法自动读取 → 额度条显示的是最后一次手写缓存值，请以 AutoClaw 顶部栏为准。
- **本机数据源**：`C:\Users\Administrator\AppData\Roaming\AutoClaw-official\logs\model-token-usage.log`（每次调用一行，含 model.global / usage.total）

<a id="zcode-context"></a>
## ZCode 会话上下文（当前会话）
- **是什么**：ZCode CLI 当前会话的上下文占用，来自 `~/.zcode/cli/rollout/model-io-*.jsonl`。
- **官方出处**：[ZCode](https://zcode.z.ai/)
- **额度**：受所用线路上下文窗口限制（常见 131k）。

<a id="zhipu"></a>
## 智谱 GLM · glm-4-flash
- **是什么**：智谱开放平台 BigModel 的免费档小模型（C 档，用户指定保留）。
- **官方出处**：[智谱开放平台模型页](https://open.bigmodel.cn/dev/api)；[glm-4-flash 免费说明](https://open.bigmodel.cn/pricing)
- **额度**：glm-4-flash 免费档可用；赠送 token 包已用完（1200万 GLM-4.5-air / 600万 GLM-4.6v / 200万通用），按次包剩 18/20、99/100，全部资源包 2026-12-20 22:46 到期。
- **接口**：`https://open.bigmodel.cn/api/paas/v4`

<a id="magpie"></a>
## Magpie → OpenCode Zen · deepseek-v4.1-flash-free
- **是什么**：本机 Magpie 本地网关（`http://127.0.0.1:3425/v1`）转发到 OpenCode Zen 的免费模型。
- **官方出处**：[OpenCode Zen](https://opencode.ai/zen)；免费额度耗尽会返回 429 FreeUsageLimitError。
- **额度**：Zen 免费额度（用尽次日或订阅 OpenCode Go 恢复）。台账 status=removed-zen-gateway-429。

<a id="opencode-zen"></a>
## OpenCode 内置 Zen · deepseek-v4.1-flash-free
- **是什么**：opencode 内置 provider `opencode`，默认免费模型 `opencode/deepseek-v4.1-flash-free`。
- **官方出处**：[OpenCode Zen 控制台/模型列表](https://opencode.ai/zen)（API 端点 https://opencode.ai/zen/v1/models）
- **额度**：内置免费；本机当前默认。

<a id="amd"></a>
## AMD Radeon 云 · DeepSeek-V4.1-Flash
- **是什么**：AMD 开发者云的 Radeon 云推理接口（免费主力线之一）。
- **官方出处**：[AMD 开发者云](https://developer.amd.com.cn/radeon/)
- **额度**：每日 1 积分，1:1 兑 Radeon 云算力券（2 倍可用量 / 每分钟 30 次）；每日首次调用扣 1 积分。**只允许 GET /models 探测，禁止对话轰炸。**
- **接口**：`https://developer.amd.com.cn/radeon/api/v1`

<a id="modelscope"></a>
## 魔搭 ModelScope · DeepSeek-V4-Pro-0813
- **是什么**：阿里魔搭社区的免费推理 API。
- **官方出处**：[魔搭免费额度公告](https://modelscope.cn/posts/1409)
- **额度**：每日约 2000 次免费调用（按次不按 token），超限 429。当前在 disabled_providers。
- **接口**：`https://api-inference.modelscope.cn/v1`

<a id="moma"></a>
## 移动云 MoMA · deepseek-v4.1-flash
- **是什么**：中国移动云 MoMA 大模型网关。
- **官方出处**：[移动云 MoMA 新闻](https://www.10086.cn/aboutus/news/groupnews/index_detail_55572.html)
- **额度**：实名新用户赠 2500 万 Token，30 天自开通起算；套餐 2026-12-24 名义到期，已 402 subscription_required、台账 removed-quota-empty（12-06 放弃续费）。
- **接口**：`https://moma.cmecloud.cn/v1`

<a id="qiniu"></a>
## 七牛云 · conatus-free
- **是什么**：七牛云 AI 推理网关的 1024 活动免费模型。
- **官方出处**：[七牛免费模型活动](https://www.qiniu.com/ai/free-models/conatus-2026)
- **额度**：活动 2026-11-30 截止；conatus-free 已返回 400 model_not_found（上游下架），台账 removed-model-not-found。
- **接口**：`https://api.qnaigc.com/v1`

<a id="deepseek-official"></a>
## DeepSeek 官方
- **是什么**：DeepSeek 官方按量计费 API（难活专用）。
- **官方出处**：[DeepSeek 开放平台](https://platform.deepseek.com/)；余额：`https://api.deepseek.com/user/balance`
- **额度**：按量计费，闲时半价。余额约 ¥-0.01 未充值（多次充值数十小时内耗尽，烧速约 ¥1.3/天）。
- **接口**：`https://api.deepseek.com`

<a id="groq"></a>
## Groq
- **是什么**：Groq 高速推理 API（免费档）。
- **官方出处**：[Groq 控制台](https://console.groq.com/)
- **额度**：必须走 Clash 代理（127.0.0.1:7897）；当前节点 IP 曾 403，台账 disabled-needs-proxy。
- **接口**：`https://api.groq.com/openai/v1`

<a id="openai-gemini"></a>
## OpenAI / Gemini
- **是什么**：OpenAI 与 Google Gemini 官方 API（环境变量接入）。
- **官方出处**：[OpenAI 平台](https://platform.openai.com/) · [Gemini API](https://ai.google.dev/)
- **额度**：必须走 Clash 代理；OpenAI 账户 429 credit_balance_exhausted（余额 0），Gemini 未充值，台账 disabled-needs-proxy。

<a id="scnet"></a>
## 国家超算互联网 · Token Plan / MaaS
- **是什么**：SCNet（超算互联网）的 Token Plan 套餐与 MaaS 通用 API。
- **官方出处**：[SCNet MaaS 特惠专场](https://www.scnet.cn/home/subject/maas/index.html)
- **额度**：Token Plan 本套餐 50,000 Credits/月（基础版 60,000），2026-12-24 到期；MaaS 通用 AK 仍 401（需控制台建 sk- key）。**严禁脚本批量探测。**
- **接口**：`https://api.scnet.cn/api/llm/v1`

<a id="gitcode"></a>
## GitCode / AtomGit CodingPlan Lite · qwen3.8-27b
- **是什么**：AtomGit（GitCode）CodingPlan Lite 体验版，走本机 AtomCode 客户端（127.0.0.1:13458）。
- **官方出处**：[AtomGit](https://atomgit.com/)
- **额度**：每 5 小时 300 次调用（按 calls 计），5h 窗口 23:38 起每轮重置；台账 key 已于 2026-12-02 18:38 到期未处置。
- **接口**：`https://llm-api.atomgit.com/v1`

<a id="baizhi"></a>
## 长亭百智云 · glm-5.3 / glm-5.2 / glm-4.7 …
- **是什么**：长亭百智云聚合网关（52 个模型：glm / kimi / qwen / minimax / deepseek / gpt / grok 等）。
- **官方出处**：[百智云控制台](https://baizhi.cloud/console/apps)
- **额度**：积分制，2026-11-26 控制台 100 积分；余额只在控制台可见（API key 访问余额接口 401）。每 3 天自动核查一次。
- **接口**：`https://ai-models.app.baizhi.cloud/api/openai/v1`

<a id="tokenrouter"></a>
## TokenRouter · deepseek/deepseek-v4.1-flash-1017-free
- **是什么**：TokenRouter 免费聚合网关的 0 价模型。
- **官方出处**：[TokenRouter](https://api.tokenrouter.com/v1/models)
- **额度**：模型页标输入/输出 0 价；算力有限，适合测脚本/调 prompt。key 至 2026-12-27。

<a id="apinex"></a>
## APINEX · free/deepseek-v4.1-flash
- **是什么**：APINEX 聚合网关免费档（deepseek-v4.1-flash / gpt-6-luna / glm-5.3-flash）。
- **官方出处**：[APINEX 计费页](https://apinex.bond/billing)
- **额度**：需先单笔充值 $5 才解锁每日 25M 免费 token（billing_error）；本机连接长期失败，台账 removed-quota-empty。

<a id="fulu"></a>
## 福禄词元 · deepseek-v4.1-flash
- **是什么**：第三方聚合中转（独立 sk- key）。
- **官方出处**：[福禄词元](https://ai.hzfzlz.com/)
- **额度**：按量计费；2026-12-07 402 Insufficient user quota（算粒 0）→ 需充值，台账 removed-quota-empty。
- **接口**：`https://ai.hzfzlz.com/v1`

<a id="ruizhixiong"></a>
## 瑞智熊 · deepseek-v4.1-flash-1017
- **是什么**：瑞智熊聚合中转（新-api）。
- **官方出处**：[瑞智熊](https://ai.cyai.asia/)
- **额度**：年卡 15,000,000 Tokens，2026-12-06 ~ 2027-12-06（控制台截图），已用 0%；key 仅绑定当前套餐链。实测 prompt 709 tokens 起步（疑网关注入），上下文按 131k 配置。
- **接口**：`https://ai.cyai.asia/v1`