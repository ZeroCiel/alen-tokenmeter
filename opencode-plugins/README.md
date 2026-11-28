# opencode 插件（规范源）

本目录是插件的规范源；实际生效的副本由 opencode 从工作区加载：

    D:\Backup\Documents\deepseek-harness\default-workspace\.opencode\plugins\model-fallback\index.ts

改完这里要同步覆盖到上面的生效路径，并**重启 opencode 常驻 server**（service.json）才会加载新代码。

## model-fallback v2.1
按额度条巡检/台账状态自动选线与跳死线：候选 = opencode.json 现存 provider ∩ FREE-LINES ∩ TOKENS（含过期判定、同 provider 取状态最优、巡检名与台账 id 别名对齐）。每次最多并行试两条并记录延迟，慢线（>6s）在有 1.5x 更快的备选时主动退避。free-amd 只做 GET，scnet/gitcode/baizhi 不做脚本探测（遵守服务条款）。运行时抓手：event 接 session.error 判死并切线，chat.message 对已判死线路就地换线。

职责边界：select_model.py 管 model 选择，sync_opencode_models.py 管线路增删，本插件只在「判死 / 被删 / 明显过慢」时改 model。
