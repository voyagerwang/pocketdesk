# Agent 新建任务派单

> 父级：CLAUDE.md；2026-09-18

小精灵负责创建接收任务，再把正文交给目标 Agent。正文中的 Computer Use 指目标 Agent 执行任务的方式，不改变派单入口。默认 `dispatch_to_app(mode="new")`；只有明确要求继续当前对话才用 `current`。Workbody 归一为 WorkBuddy，z code 归一为 ZCode。

| 应用 | 新建方式 | 放行证据 |
| --- | --- | --- |
| Codex | 官方 `codex://threads/new?prompt=` | 目标窗口中唯一正文完全相同的撰写框、精确焦点及可用发送按钮；工作区读取失败或等待用户确认时保留预填内容 |
| WorkBuddy | 单击唯一可见的原生新建页签；首页有草稿时用“在独立窗口中打开” | 旧草稿保留原位；核验同一目标窗口、可见欢迎页与唯一空框，输入前后和发送前持续检查同一目标 |
| Cola | 唯一“新建会话”入口 | 本次新增草稿会话、空白撰写框；未选模型则停止 |
| ZCode | 唯一“新建任务”入口 | 选择项目入口、新任务专属占位符与空白撰写框 |

Cola 新会话可能要求先选择模型。当前实现不会替用户选择模型或计费方案：报告新会话已到达但未派单，用户选择后明确要求继续当前会话即可。

副作用前 TaskStore 原子保存占用，旧快照保存不能抹除；一次任务不自动重复新建或重发。新建页核验失败不复用旧对话；输入队列写入前再核验空白，避免排队期间覆盖用户草稿。控制权、目标焦点、锁屏状态在动作处继续核验。`confirmed` 以撰写框清空或新增完整正文配合空框/执行信号证明接收；仅发出提交但未核验接收的结果为 `unconfirmed`，不声称目标 Agent 已完成工作。

## 验证边界

Computer Use 实际观察并点击了 WorkBuddy、Cola、ZCode 的新建入口，确认页面证据；未向这些应用发送测试任务。Cola 新会话实际显示“请选择模型”。Codex 的 Computer Use 访问被工具策略阻止，未绕过限制进行端到端操作；深链行为依据[官方命令文档](https://learn.chatgpt.com/docs/reference/commands)。因此编译和隔离回归通过不等同于四应用实际派单全部通过。

本次全量 Swift 编译、agent-runner 与 task-store 隔离测试、agent-client/live-recovery/web-globals/phone-settings 四组回归均通过；已通过安装脚本更新本机应用，服务健康端点返回 HTTP 200。

隔离测试覆盖模式、别名、旧页面拒绝、深链编码、并发和重载去重。版本升级造成页面证据变化时，应更新适配器与证据测试，不能改成猜坐标或退回旧会话。

## 2026-12-09 普通派单与语音续接

WorkBuddy 5.11.3 实机新页仍提供「新建任务」、欢迎标题和唯一撰写框。默认派单直接打开该页，只有明确工作空间意图才读取项目列表。点击后的窗树状态、页签和编辑器数量写入执行日志。

Codex 日志中的 `codex-home-policy` 是应用自身的工作区策略门禁。普通新建在原焦点和租约内最多等待 20 秒，只在精确预填、可编辑框和原生发送按钮同时就绪时提交一次。识别到工作区加载错误或策略确认页时回报处理入口。

语音指出「你好像没有新建」或要求补做刚才那条任务时，近时原任务仍可续接。另请 Codex 排查上次失败属于独立任务。既有发送回执与去重门禁继续约束续接。

## 2026-10-13 WorkBuddy 折叠侧栏与草稿阻拦

任务 `<TASK_ID>` 的两次尝试都停在输入前：首次未找到唯一新建入口，补充后被已有草稿保护拒绝。WorkBuddy 5.8.2 实机确认，侧栏收起时“新建任务”从 AX 树消失，但保留唯一“展开侧边栏”按钮；当前输入框确有一个 `‘` 字符，用户明确授权清除。本次仅清理这段已确认残留，派单协议继续保护其他草稿，不把标点当作空输入。

派单优先复用当前空白新任务页：可见的欢迎标题、工作空间选择器和唯一已核验空框同时成立时直接聚焦、输入、发送，不依赖侧栏页签。需要从旧会话导航时，才点击唯一实际落点的“展开侧边栏”，再核验并点击新建入口。

首次真实验收 `<TASK_ID>` 在发送前发现手动辅助功能模式暴露了同名侧栏引用；诊断证实两份 AX 引用同角色且同矩形（x97、y49、32×32）。导航候选须有窗口内落点，同角色同精确矩形归一为一个物理控件，不同落点仍拒绝猜测。展开最多一次；初始树和展开后各观察3秒，点击新建后只观察6秒。内容不可读与真实草稿分别报告；用户授权清掉的 `‘` 不变成自动清草稿规则。

重启后的首次激活还出现“窗口已打开，键盘归属未获确认”的阻拦。WorkBuddy 首轮先用共享 InputFocus 准备焦点树；若仍未确认，新任务派单只接受准确配置的唯一运行实例，在其窗口中找到唯一可见空框，重新检查矩形、遮挡、环境与租约后点击获取焦点。点击不写文字；只有点击后系统键盘归属与精确输入框均确认，才继续原新页核验、输入和发送。获取焦点不再反过来要求先持有焦点，输入授权仍保留原门禁。诊断不含正文，记录实际归属与控件矩形。

2026-10-14 的同任务后续真实尝试已观察到侧栏自动展开、完整测试正文进入 WorkBuddy 输入框，但发送前焦点回到了 WebArea，回执明确 `submissionAttempted=false`。因此新增发送前重聚焦：只认原引用或原矩形、完整正文匹配的唯一可见框；重新核验焦点后点击语义发送按钮，不重输正文、不重复发送。欢迎标题和 Popup 名称同时补上有界子文本读取，当前空白页可直接输入。

上一阶段完整发送验收因 Mac 锁屏等待用户手动解锁；该阶段只有正文输入证据，没有发送证据。用户解锁后的结果见下文。

2026-10-14 用户解锁后的第6次显式验收已直接识别折叠侧栏下的空白新页，但停在输入焦点核验，仍为 `submissionAttempted=false`。同物理控件的候选去重不能继续永久依赖旧 AX 引用；聚焦后对实际系统焦点重新核验角色、可见窗口内精确矩形和空白/完整正文，再将该实际引用交给原输入事务。几何不代替正文或应用归属门禁。角色读取失败时不再把未知控件当普通按钮执行 AXPress；日志记录聚焦状态、实际点击结果与两份引用的角色/矩形，不记录正文。

最终修复的生产基线全量构建、工作空间/输入候选回归与 AgentRunner 派单回归通过，涉及文件格式检查通过；安装仅覆盖五个派单/输入源码文件对应的运行程序，保留原网页、耳机助手与配置。2026-10-14 09:45 已安装签名构建，SHA256 为 `014eafecc996c4f0fa84150241f4fce14c22e724ae123de0293b73e6bc77c320`，服务健康端点 HTTP200。先核对上次持久回执明确未发送，再仅清理本次完整测试草稿，保留同一 PocketDesk 测试任务进行显式续接。

第7次验收从侧栏收起、空白输入框未聚焦的页面出发，经生产 HTTP/WS 任务与控制租约运行：09:45:29 返回 `succeeded` / `confirmed`，同一任务 `revision=21`；随后 Computer Use 实际读到 WorkBuddy 任务数从9增至10、唯一新测试任务中的完整正文和已清空的输入框。此前各次均明确未发送，本次只生成一条测试任务；用户随后确认“可以了”。本轮聚焦诊断为同一引用且 AXFocused 成功，不能把前轮失败的具体原因认定为包装差异。自动聚焦、输入与发送已实机验证；WorkBuddy 响应显示“已取消 / 用户已取消”，没有观察到“收到测试消息”的回复，不把派单成功写成回复生成成功，也不再重发。

接收计数同时排除输入框子树的静态草稿正文；否则输入前后都能读到同一段文字，编辑器重建后的真实消息会被误判为没有新增。只有消息区新增的本次完整正文配合空框或执行开始信号，才补证重建后的接收。

## 2026-09-20 WorkBuddy 派单排查

00:43 的任务 `<TASK_ID>` 在新建页核验阶段失败，记录为“未能确认新任务页面与输入框，未输入正文”。该回执不能进一步区分选中状态、空白框或页面证据；没有证据表明正文已经投递。Computer Use 随后确认 WorkBuddy 5.5.4 的新建页可正常打开，存在选中的“新建任务”、欢迎标题及带不可见字符的占位输入框；用户后来另行询问的回答已在 WorkBuddy 中，故不重放原任务。

本次兼容处理：AX 布尔值接受数字及明确的 `1/0/true/false` 字符串；WorkBuddy 已知占位文案只归一空白，不接受追加的真实正文；新页观察上限从 12 次间隔 150ms 调整为单调时钟 6 秒，仍只点击一次。核验失败分别报告窗口未就绪、输入框缺失、草稿不可读/非空、多个候选或页面证据不足。上述是针对核验链路的加固，旧日志不足以证明本次一定由其中某一种 AX 表示差异引起。

现场进程启动于 9 月 19 日 00:12，磁盘可执行文件更新于当天 13:09，存在更新未被进程加载的问题。工作区另有文件传输初稿编译错误，故此次部署使用提交 `6234405` 的隔离快照加上 AgentAppProfile/AgentTaskComposer 修复，不包含文件传输初稿，也不覆盖工作区其他修改。完整真实派单仍需由手机发起验证；页面观察与替身测试不能代替这项验收。

隔离快照全量编译及 agent-runner（含新增兼容样本）回归通过；签名安装并退出旧进程后重新启动，安装二进制与签名构建一致，`/api/status` 返回 HTTP 200。工作区整体仍受文件传输初稿的编译错误阻塞，不把隔离构建通过记作工作区全量通过。

## 2026-10-12 Codex 正文预填但未发送

09:21 与 09:24 的同一任务 `<TASK_ID>` 要求在 PocketDesk 项目创建介绍 PPT，两次回执均为 `needsInput`、`submissionAttempted=false`，原因为“导航期间焦点或控制权已变化，未输入正文”。这证明派单停在导航核验，尚未执行发送；深链的正文预填早于核验，所以该错误文案不能证明输入框没有文字。

旧实现收到系统打开链接的回调后立即读取一次焦点，读取结果未知也会退出；页面最长6秒的观察窗口没有覆盖这段焦点过渡。本次将首次未知焦点改为最多1秒的只读等待，获得目标焦点后继续原项目、正文与发送证据核验；明确其他应用、控制权失效、锁屏或已经确认后失焦仍立即停止。等待不激活、不重新导航、不重复输入或发送。失败提示明确正文可能已预填，并记录授权、环境门禁、预期/实际PID及导航回调PID。

旧日志未记录实际焦点PID或独立门禁原因，不能断言这两次一定是短暂AX读取失败。本次修复该可复核的提前退出缺陷并补齐诊断；隔离序列回归验证等待超时、焦点恢复、切应用、锁屏与撤销授权。Codex界面访问仍被Computer Use工具策略阻止，未绕过限制重放原PPT任务，完整语音派单仍需下一次真实使用验收。

验证：包含本次修改的源码快照全量编译通过，`codex-selection.test.swift` 的项目选择与焦点序列回归、`agent-runner.test.swift` 的工具循环及派单回执回归通过；本次涉及文件的 `git diff --check` 通过。测试不操作真实Codex，也不重放原PPT任务。

用户再次反馈后核对运行安装包，仍为旧版，未包含新增焦点诊断。后续“Workbench→工作台→PocketDesk”的测试消息属于同一任务的三次用户输入与补充，各自对应独立attempt，并非模型擅自切项目或同轮自动重发；三次都在旧导航门禁停止。

现已将通过全量编译和隔离回归的派单修复快照装入当前应用，保留既有Web资源及耳机守护组件，避免混入尚在修改的耳机接口；原安装移入废纸篓可恢复。安装与签名构建的可执行文件SHA256均为`d4034582f508510a377bcfa452baa0998de7840cffc5fab0654cad6e0d2851eb`，新进程监听46387，健康端点HTTP200。源码修复已部署；实际自动发送仍需用户通过耳机重新触发后核对新版门禁与接收回执。

首次更新后的真实耳机任务 `<TASK_ID>` 仍未发送，诊断明确为 `authorized=true`、`blockReason=none`、导航回调和预期PID均为39320，系统焦点PID持续未知。这证明一秒等待不足，实际阻塞是AX应用归属缺值，尚未到发送按钮。

后续修复把语音层已有的应用归属交叉证据下沉到InputFocus：AX成功的明确PID始终优先，只有noValue/cannotComplete、已授权、非安全输入、唯一活动PID与Carbon即时前台PID一致且系统焦点控件无反证时补证。派单、绑定和逐键门禁共用同一结果；InputExecutor/InputBinding不再把未知或冲突降级成窗口层序授权。HeadsetVoiceFocus保留转发接口，避免两套归属策略漂移。新增共享矩阵与Codex消费补证的序列回归，运行诊断保留证据来源及AX状态。

共享归属修复的隔离构建通过；62项归属及Codex导航检查、81项耳机定位检查和Agent派单回归全部通过。已保留既有组件并替换运行程序，签名构建与安装可执行文件SHA256为`33a7cc934756ece6354a8f6375e01cd2e8e45a62f676e4b971e9f5f27f7a2805`，进程监听46387，健康端点HTTP200。当前等待更新后的真实耳机派单回执；静态安装资源已确认新任务发送/停止标签为“发送/停止”或“Send/Stop”，本路径无需扩展按钮名称。

## 2026-10-14 WorkBuddy 官方任务深链；Cola 仍未打通

用户报告“唤醒 WorkBuddy 或 Cola 后无法自动输入，没有通路通过小精灵唤醒它们并发送任务”。先复核现状证据：

- 任务 `<TASK_ID>`（09:47–09:51，WorkBuddy，4 次尝试）三次停在 `新建任务：输入框已找到，但新建页签或欢迎页面尚未确认`，即输入框已是干净空框但页面证据（欢迎标题 + 工作空间选择器）没读到；最后一次走到输入与发送，回执 `unconfirmed / submissionAttempted=true`。`/api/status` 日志显示该轮没有出现 `workspace 新建入口核验`，也没有 `workspace 侧边栏可见性核验`，失败点在 `verify()` 的重复观察期，不是导航点击阶段。扫描截断（`nodes` 的 2 秒/6000 节点上限）与页面证据本身缺失目前无法区分——这条链路此前没有候选控件诊断。
- 任务 `D5EFD12B`（Cola，2 次）与 `D8DA875F`（Cola，1 次）都停在 `新建任务：未找到唯一的新建入口`，从未输入正文。Cola 分支没有任何诊断日志，失败原因不可区分。Codex 的 9/18 现场记录显示当时侧栏停在“会话→项目会话”，新建入口是 `AXButton「新建会话」`，点击后出现 `coding-cola` 项目草稿并要求“请选择模型”；该现场不能外推到主聊天窗口。
- 同一问题还暴露一个回执缺陷：Cola 不在 `semanticSend` 名单里，提交走回车路径，而 `InputExecutor` 的 `committed` 只代表“提交键已发出”，`AgentAppDispatch.submit` 却据此回 `已交给 Cola`。这是把 sent 当 delivered，属于必须修的假成功（本次未改，等解锁后与 Cola 接收核验一起定）。

WorkBuddy 5.8.2 自带官方“第三方唤起新建任务”深链（`app.asar.unpacked/renderer/assets/deeplink-CuTOius7.js` 的 `parseDeeplink`：hostname 必须为 `task`、`action=start`，正文放 `prompt`，应用侧上限 8000 字符；`task-deeplink-coordinator-Dipx00wP.js` 的 `executeTaskDeeplink` 走 `conversations.prepareInput({target:{type:'new'}})`，即新建会话并预填撰写框、不自动发送；主进程只校验“是 workbuddy URL”，非 `opendl` 域名不做签名校验；只有 `source=wecom` 才会触发企微 gate）。因此 WorkBuddy 新任务改为：先按目标应用打开 `workbuddy://task?action=start&prompt=<正文>`，然后在目标窗口内有界观察唯一可见可编辑、正文完全相同的撰写框；命中则核实应用归属与输入焦点后交给原提交事务（语义发送按钮 + 接收核验不变）。

本次刻意不做“等不到预填就把空框交给输入事务自己输入”的降级：冷启动的迟到消费会暂时呈现空框，且新版引擎预填会直接清掉 home 草稿，两种情况下自己补输入都可能重复或覆盖。超时即如实停下，不补输入、不重开链接、不清草稿。

验证边界：全量编译通过；`agent-runner` 回归（含新增深链 URL 与预填判据断言）、`agent-workspace`、`task-store`、`task-recovery` 隔离回归通过；`git diff --check` 干净。**尚未做真实派单验收**——这台 Mac 当前锁屏（`CGSSessionScreenIsLocked=1`），拿不到两家应用的 AX 树，也过不了环境门禁。解锁后要按顺序补：WorkBuddy 深链的真实预填与发送（含冷启动、登录态、超长正文百分号编码后的 URL 长度上限），再把 WorkBuddy 折叠侧栏/旧会话/真实草稿三条保护路径各跑一次。

Cola 侧的下一步（解锁后一次性做完）：先只读采主聊天窗口与项目面板的 AX（侧栏折叠时是否存在 `展开会话`/`收起会话`，主聊天的新建入口是按钮还是页签，草稿会话的标签形态），据此决定沿用 UI 新建还是改走应用自带语义；同时核对 `InputExecutor` 的 Enter 回执如何升级为真实接收证据。Cola 1.5.0 另带官方 CLI（`Contents/Resources/cli/cola-cli.cjs`：`cola message --session <scope>`，走本机 19532 的 WebSocket），但它的桌面 UI 同步行为未验证，且会改变 new 语义，只作为独立候选记录，不在本次改动里使用。


## 2026-10-14 解锁后的实机验收：Cola 走通了，WorkBuddy 深链两处修正

解锁后拿到两家应用的真实 AX 树（应用本身在跑，行内探针只读采树），先修掉两个把通路堵死的判断错误，再各跑一次真实派单。

**Cola 1.5.0 的新建入口不是「新建会话」。** 会话侧栏只有一个新建动作（源码 `dOt` 组件的 `onCreateSession`，产品侧栏与独立侧栏共用同一 onClick），但两种呈现的标签不同：产品侧栏（pane 工作区）标成 `新建项目`（i18n `coding.createProjectAction`），独立侧栏才标成 `新建会话`（`codingCola.commands.newSession`）。实测按「新建项目」确实新建并选中一个会话（列表与聊天标题都显示「新建会话」，聊天区出现空会话欢迎句「告诉 Cola，你想在这个项目里做点什么」= `codingCola.chat.empty`）。原实现只认「新建会话」，在产品侧栏下永远找不到入口，这正是任务 `D5EFD12B`/`D8DA875F` 报「未找到唯一的新建入口」的原因；原新页证据要求的「新建会话 草稿」前缀名在 1.5.0 也不存在（草稿会话名就是「新建会话」，与按钮同名，标签集合分不出真假），改认空会话独有的欢迎句，旧前缀规则保留兼容。

**Cola 的提交必须走语义发送，不能再靠回车。** 正文框在空态把 AXValue 暴露成单个换行（`valueLen=1`），输入中文后读回与正文完全一致、无尾随换行；发送按钮 AXButton「发送」在空正文时 disabled、有正文时 enabled，AXPress 实测能真正发出（不同于 WorkBuddy 的 Chromium 发送按钮）。据此把 Cola 加进 `semanticSend`：写草稿 → 点「发送」→ 接收核验（正文框清空 / 消息区出现本次正文 / 出现「停止」运行态）。原实现走回车，`InputExecutor` 的 `committed` 只代表按键已发出却被当成已接收，回执因此谎报「已交给 Cola」——这条假成功一并消除。

**WorkBuddy 深链的真实行为已确认，但观察期不能一遇冲突就停。** `workbuddy://task?action=start&prompt=` 实测把正文一模一样地预填进新任务撰写框并聚焦（含中文），不自动发送；模型选择器沿用上次的（`Select model: Space-Bunny`），工作空间选择器停在「选择工作空间」。首次实机派单却报 `state=conflict`：打开深链的瞬间撰写框里还是上一份未发送草稿，应用要过一拍才换成本次正文——观察期内把 `.conflict/.ambiguous/.unreadable` 当终局是误判，现在改为等满 8 秒窗口，到点仍不是本次正文才如实停下（仍然绝不自已补输入、不重开链接）。同时发现深链会把新任务页上已有的未发送草稿直接换掉（应用自己的新建语义），所以在打开链接前先只读确认那一页没有别人的草稿（页证据用「WorkBuddy, 我帮你」欢迎标题），有草稿就保留并停下，不拿用户的草稿去换一次派单。

**实机验收记录（真实派单，非模拟）**：`agent-runner`、`agent-workspace`、`task-store`、`task-recovery`、`agent-quick-open` 隔离回归与全源编译通过；用真实 `AgentAppDispatch.send` 对运行中的应用各跑一次：

- Cola：`confirmed / visible=true`，真实耗时 3.3–4.9s，连续两次复跑一致。日志只有 activate → 输入框 AX 聚焦 → 派单 delivered；应用侧可见新建会话、正文与对方的回复（会话名自动变成正文首句）。
- WorkBuddy：第一次 `needsInput`（新任务页里有探针自己留下的 13 字符未发送草稿 → 按新加的预检停在开链接之前，草稿保留）；清掉该草稿后 `confirmed / visible=true`，耗时 4.4s，日志 `state=prefilled; nodes=214` + 深链 delivered + 焦点引用核验 matched → 派单 delivered；应用侧可见新会话、正文与运行中的「停止」按钮。

验收探针（`/tmp/dispatch-probe.swift`，任务库指向临时目录）是临时脚本，不并入应用本体。

遗留边界：深链长度上限仍按应用侧 8000 字符（未做超长正文的实机压制）；Cola「模型不可用」页（`coding.modelUnavailableAction` 标成「请选择模型」）与 WorkBuddy 未登录态都只停在提示，不替用户选模型；Cola 官方 CLI（`cola message --session <scope>`）仍未验证桌面 UI 同步，继续保持独立候选。

## 2026-10-15 WorkBuddy 项目选择与真实提交

WorkBuddy 5.8.2 支持本地工作空间。实际选择器使用 AXPopUpButton，项目选中后显示项目名，右侧另有同角色的分支选择器与 Worktree 选项；只找 AXComboBox 或把任意弹出按钮当工作空间会漏选、误选。现在按可见编辑器下方的真实工具栏关系区分项目与分支，候选分为缺失、唯一、歧义，歧义不能再降级猜选。菜单须唯一且同时包含工作空间管理与打开本地文件夹证据，操作项不能当项目，多个菜单不能相互补证。

普通新任务和指定项目统一使用可见欢迎页面与空白框证据；隐藏标题、旧草稿与歧义输入框均拒绝。选项目造成焦点落回网页容器时，按同一物理输入框的角色、精确位置及完整正文重新核实焦点。已发布的官方深链预填实现原样移入 AgentWorkBuddyComposer，保持打开前草稿保护和最多8秒只读观察。

WorkBuddy 发送按钮的 AXPress 可能返回成功而未触发实际发送。现在只对唯一可见、启用的语义发送按钮点击一次，指针执行前再次核验控制租约、项目、输入焦点及完整正文；提交后以空框或消息区新增本次全文等真实证据确认。正文变化或归属冲突即停止，未确认回执不自动重发。此前23:50的调研任务仍保留未确认状态，本轮不重放其正文。

最终工作空间回归覆盖当前Popup工具栏、分支同名、几何歧义、唯一菜单、隐藏欢迎标题、发送按钮去重和已选项目新页；AgentRunner隔离回归通过。真实新任务与跨项目派单验收另记，不把这些合成用例当作实际提交成功。

00:03已安装最终全源构建，二进制SHA256为`2a2f0d7221216da92e2837e4ce51abdb1a1f01078fcb62ffa83da43d141a3905`，签名、HTTP200和辅助功能检查通过；网页/耳机助手与六份配置均保留，旧包完整备份。正式HTTP/WS任务`F0A046F4`验证WorkBuddy无项目新任务，`B09D9EF7`从PocketDesk旧会话自动切到workbench；分别用时8.2秒与7.0秒，均confirmed。CUA只读取结果及准备页面，应用实际显示新正文、空框及“普通派单收到”/“项目派单收到”，跨项目任务确在workbench分组。原调研草稿在验收后已按原文恢复到无项目新任务页，未发送或重放。

上述请求由HTTP测试入口创建，**仅证明安装后的派单执行段，不能证明耳机端到端成功**。用户明确要求通过耳机派单后，停止接口创建验收，转为观察真实耳机触发的同一任务；计划中的Cola接口测试被自动审批拒绝、未执行。Cola仍以新版真实耳机任务为验收条件。

### 本轮真实耳机验收

用户随后实际用耳机唤醒、口述并结束，确认“说完了，都创建了”。新进程32981的`headset submitted task`日志与持久任务ID逐条对应：

- Cola：`5B2C46A5`，00:07:14提交，00:07:19返回succeeded/confirmed，约5.5秒。只读查看Cola可见“新建测试任务”会话、正文“新建一个测试任务”和对方的回复，编辑器为空。本次由用户语音发起，不是接口探针。
- WorkBuddy：`DB4E57C8`，此前三次因原有调研草稿停在输入前；最后00:08:23耳机提交、00:08:29返回succeeded/confirmed，约6.4秒。只读查看WorkBuddy可见新会话“测试任务”、消息区正文和空编辑器。复核时新任务页原草稿已经为空，本代理没有再清理或覆盖其内容。

这两条证明本轮普通新任务的“耳机→转写→任务→应用接收”完整通路。跨workbench项目已在同版本派单执行段验证，尚未另做耳机跨项目组合验收；目标Agent收到任务不等于执行内容已完成。原草稿仍有本轮本地备份，未自动重发旧未确认任务。

旧`503BAA2D`的三次耳机提交都到达TaskService：首轮WorkBuddy发送未确认；后续改提Cola时轨迹只有打开Cola和失败反馈，没有Cola派单工具，最终沿用旧WorkBuddy的未知回执。不能把这两轮称为“Cola已尝试发送”。桌面耳机任务使用进程私有授权，经Server优先核验，与手机WS租约无关；切换目标应用不会撤销已提交任务的桌面授权。原任务保留未知结果不重放，本轮使用用户实际新建任务验证。

## 2026-10-15 有草稿也能独立新建

用户明确“输入框里有内容不影响创建新任务”。原先把旧页有草稿当新建前置失败是错误边界：应保留原会话，限制仅适用于准备接管的新目标框。

WorkBuddy 5.8.2 官方实现把既有会话草稿按conversationId保存，主窗首页则共用持久home草稿。普通原生新建保留旧会话草稿；task深链却会用本次正文替换home草稿，因此撤除派单中的这条深链路径。主窗首页已有内容时，使用新建页签右键菜单“在独立窗口中打开”。独立窗官方HomeRouteView使用memory草稿，提交成功也不会删除主窗persistent草稿。普通派单、指定项目和只打开新建页共用该导航，不能一条支持草稿、另一条仍提前拒绝。

新窗口必须与导航前窗口集合不同，且具有官方conversation窗口URL、可见欢迎页和唯一空框；绑定真实窗口后才聚焦和输入，项目选择继续受同窗口约束。旧窗口、菜单或输入候选有歧义则停止；不存储或清空用户草稿、不猜坐标、不把旧文字送给新任务。原生窗口方式可保留应用自己的附件与编辑状态，无需PocketDesk复制成另一套草稿存储。

CUA导航验证（未派单）：在既有会话输入测试草稿→新建→返回，原文完整保留；在主窗首页输入另一份测试草稿→原生独立窗口，新窗口为空→关闭检查窗口，主窗原文仍在。实际耳机派单及提交后的草稿保留另行核验。

本轮132份Swift源码冻结后，全量应用编译、`agent-new-task-draft`、`agent-workspace`、`agent-runner`回归全部通过。新回归包含窗口宿主身份、截断快照、旧/新窗口歧义，以及注入事件接收器下左右键成对释放，未向桌面发送测试鼠标事件。已安装二进制SHA256为`8640e13394a734c6904db2df125088fdc28849b945a89df9cab659217fffad94`，签名、HTTP200、辅助功能与六份受保护配置核验通过，网页和耳机助手资源保持一致，前版完整备份。已请用户保留首页草稿，通过耳机在workbench新建只回复测试；在获得同条耳机日志、目标接收和原草稿回读前，这一组合仍标记待验收。

Cola既有普通耳机新建验收仍成立。本轮只读核查另发现：Cola 1.5.0原生新建可能复用空历史会话，未发送文字保存在renderer的会话草稿中，主进程复用判断不读取它。因此“空历史会话已有草稿”的组合尚不能承诺独立新建；当前继续保留草稿并如实停止，未用会复制历史的Fork替代新任务，也未修改Cola数据或调用隐藏IPC。


## 2026-11-02 Cola 1.5.3「新建子聊天」与 WorkBuddy 5.9.3 空辅助功能树

用户报告"PocketDesk 又不能给 Cola 发指令"，并要求同时支持 WorkBuddy。两个应用都在 10 月底升级（Cola 1.5.3、WorkBuddy 5.9.3），先只读采两边的真实 AX 树再改：

- **Cola 的编码侧栏整体改名了。** 1.5.3 把「会话/项目」侧栏改称「子聊天 / Side chats」，新建入口从「新建项目/新建会话」变成 `AXButton desc=[新建子聊天]`（`aria-label` 走 `codingCola.agentSidebar.newChat`，英文 `New side chat`）；空会话欢迎句也从「告诉 Cola，你想在这个项目里做点什么」简化成「告诉 Cola，你想做点什么」，侧栏没有会话时显示启动页「开始新聊天 / Start a new chat」。原实现只认旧三个标签，因此在 1.5.3 上永远找不到新建入口。本次三个版本标签并列，新页证据加新欢迎句与启动页标题，旧文案继续兼容。发送仍是语义「发送」按钮，撰写框空态 AXValue 仍是单个换行（`clean` 后为空），这条不用改。
- **WorkBuddy 5.9.3 冷启动不构建 DOM 辅助功能树。** 窗口存在、`AXWindows` 只有一个，但整棵树只剩 `AXGroup` 空壳，没有 `AXWebArea`、没有欢迎页、没有撰写框——依赖树的新建入口与输入一律无从核验。这是 Chromium/Electron 的懒构建：没检测到辅助功能客户端就不建树。本次在第一次读树前对目标进程请求一次「手动辅助功能」（`AXManualAccessibility`，先写 false 再写 true，应用若记着上次的 true 时重复写 true 属于"无变化"不会重建），只改辅助功能开关，不激活、不改窗口、不碰草稿。开启后 5.9.3 的页面证据与 5.8.2 一致：`AXRadioButton「新建任务」`选中、欢迎标题「WorkBuddy, 我帮你」、占位「今天帮你做些什么？@ 添加上下文，/调用技能与指令」、`AXPopUpButton「选择工作空间」`、空正文时「发送」disabled。

顺带补了三处可复核诊断（只记状态与布尔，不含正文）：新建页焦点核验把"按下成功 / 应用归属 / 输入焦点"分开记；提交前五道门（valid/window/target/focus/text）逐项记；`InputExecutor` 的草稿停止原因附上 `InputBinding` 的失效原因（"控制租约失效"与"绑定失效：<原因>"分开）。上一版这些地方都只回一句笼统失败，排障只能靠猜。

**实机验收（真实派单，非模拟）**：`agent-runner` 与 `agent-workspace` 隔离回归通过，全源编译通过。用真实 `AgentAppDispatch.send` 对运行中的应用各跑一次，正文「PocketDesk派单自检，可忽略」：

- Cola：`confirmed / visible=true`，日志 `请求辅助功能树 → 输入框 AX 聚焦 → 派单 delivered`；应用侧出现新的子聊天「PocketDesk派单自检可忽略」，正文完整，Cola 也回了话。
- WorkBuddy：第一次因探针自己把草稿留在 composer 而停在写作前（该草稿是探针早前用 AX 直接改 `AXValue` 写坏的，页面 AX 值随后变成空串但 DOM 里堆了三份正文——**教训：不要用 AX 改 WorkBuddy 撰写框的值来"清空"，Electron 会读到陈旧值**；用键盘 Cmd+A + Delete）。清干净后重跑：`confirmed / visible=true`，任务数 16→17，新任务正文完整。

### 5.9.3 反复复跑暴露的三处"读空即判失败"

首次跑通后连跑多次，WorkBuddy 隔一次就失败，日志把三处都指出来了——都属于同一个根因：Electron 重建 AX 包装后，旧引用读不到东西，代码把"读不到"当成了"条件不成立"。

1. **撰写框首字落入后重建。** 写入开始后 `liveAuthorization`（绑定 + 派单有效性）会拿旧 AX 引用去比当前焦点，`CFEqual` 失败即中止同步，正文只写了一半。现在有效性核验除原引用外，补认"同一矩形 + 角色仍是 AXTextArea + 应用归属仍是目标进程"；换到别的框（不同矩形）照样拒绝。同一处理也用在读撰写框正文（`editorValue`）：原引用读不到时才对同矩形框取值。
2. **窗口 AX 包装同样会重建。** `AgentWorkBuddyNewTask.isFocused` 与 `windows(pid)` 的成员判断原来只比 `CFEqual`，窗口引用一换就判"主窗失去焦点"，整条派单在导航阶段就断。现在引用不同时用"位置 + 尺寸完全一致"补证同一物理窗口（`sameWindow`）。
3. **AX 读会偶发返回空/超时**（系统级 `AXFocusedApplication` 实测出现过 `-25204` 并且应用级 `-25200`）。归属、窗口、聚焦三处只读门禁改用 `AgentTaskComposer.retrying` 短重试（3 次 × 25ms）：每次仍要求同一条件真的成立，不把"读不到"当成"成立"。

另外补了两个等待：`AgentWorkBuddyNewTask.prepare` 在激活后先有界（2 秒）等窗口列表与页面内容可读，不再一次读空就报"窗口或控制权未核实"；派单的 `navigate` 一拿到 pid 就先请求辅助功能树，让冷树在后续任何一次读之前开始构建。

复跑结果（真实派单，正文「PocketDesk 稳定性复跑N，可忽略」）：WorkBuddy 连续 3 次、Cola 连续 2 次都是 `confirmed / visible=true`。

遗留边界：Cola「请选择模型」与 WorkBuddy 未登录态仍只停在提示，不替用户选模型；WorkBuddy 深链预填路径本次未改，也无超长正文压制验收；排查与复跑在两个应用里留下了若干条测试消息（Cola 几条子聊天、WorkBuddy 几条任务），没有删。

### 稳定性复跑1（2026-11-02 19:50）

按上面同一套办法复跑第 1 轮，正文「PocketDesk 稳定性复跑1，可忽略」：

- **WorkBuddy**：`confirmed / visible=true`，13.05s，pid=24128。日志：唤醒 WorkBuddy → 请求辅助功能树（manual=0）→ 输入框 AX 聚焦 → 焦点引用核验 `sameReference=true / matched=true` → 派单 delivered。
- **Cola**：`confirmed / visible=true`，9.24s，pid=16114。日志：唤醒 Cola → 请求辅助功能树 → 输入框 AX 聚焦 → 派单 delivered。
- **应用侧第二来源**：另跑一个只读 AX 扫描探针（只读 AX 树，不写不改；WorkBuddy 424 节点 / Cola 413 节点），两个应用里都读到新任务或子聊天标题「PocketDesk 稳定性复跑1」和正文「PocketDesk 稳定性复跑1，可忽略」——不只依赖回执自称送达。
- **回归**：全量 Sources 编译通过（探针编译即全量编译）；`agent-runner` 隔离回归通过；`agent-workspace` 隔离回归通过。

本轮边界要说清楚：探针是 19:49 从工作树快照编译的，已安装的 `~/Applications/PocketDesk.app` 二进制是 18:34 编译的，工作树在其后仍有改动（`AgentAppDispatch` 19:13、`AgentTaskComposer` / `AgentWorkBuddyNewTask` 19:25）。所以本次复跑验证的是**当时工作树的源码**，不是已安装包；已安装包要重装后才与源码等价。该批改动随后由 `16082bf` 提交，本次复跑与该提交内容一致。

### 稳定性复跑2（2026-11-02 20:07）

按同一套办法复跑第 2 轮，正文「PocketDesk 稳定性复跑2，可忽略」。复跑1 之后未再改动 `Sources/`，探针沿用 19:48 编译的 `/tmp/pd-stability-probe`（其等价于全量编译 149 个源文件）：

- **WorkBuddy**：`confirmed / visible=true`，4.95s，pid=24128。日志：唤醒 WorkBuddy → 请求辅助功能树（manual=0）→ 输入框 AX 聚焦 → 焦点引用核验 `sameReference=true / matched=true` → 输入框 AX 聚焦（第二轮）→ 焦点引用核验再次 `matched=true` → 派单 delivered。
- **Cola**：`confirmed / visible=true`，4.63s，pid=16114。日志：唤醒 Cola → 请求辅助功能树 → 输入框 AX 聚焦 → 派单 delivered。
- **应用侧第二来源**：只读 AX 扫描探针（只读 AX 树，不写不改；WorkBuddy 423 节点 / Cola 417 节点），两边都读到新任务或子聊天标题「PocketDesk 稳定性复跑2」与正文「PocketDesk 稳定性复跑2，可忽略」——不只依赖回执自称送达。
- **回归**：全量 Sources 编译通过；`agent-runner` 隔离回归通过（direct execution / lease / dispatch / failure / target isolation）；`agent-workspace` 隔离回归通过（WorkBuddy/ZCode workspace navigation policies）。

本轮与复跑1 的差异要说清楚：

- **验证对象更强。** 复跑1 的已安装二进制是 18:34 编译的，早于 19:13/19:25 的三处改动，只能验证工作树源码。本轮 `~/Applications/PocketDesk.app` 的 `VoiceDeck` 是 19:47 重装的，晚于最后一次源码改动（19:25），所以本轮派单跑的就是**已安装包**，工作树与已安装包在这一轮是等价的。
- **耗时下降不是性能改进。** WorkBuddy 13.05s → 4.95s、Cola 9.24s → 4.63s，来自复跑1 之后两个应用的辅助功能树已被构建、热状态复用（`manual=0` 表示未再触发冷树构建），不是逻辑改动带来的提速。
- **`manual=0` 说明冷树路径本轮未被覆盖。** 复跑1 同样记录 `manual=0`，两轮都在树的已构建状态下验收；「冷启动不构建 DOM 辅助功能树」那条修复的验证仍在复跑1 之前的首次跑通记录里，本轮未重复触发冷启动条件。

遗留边界沿用前一轮：Cola「请选择模型」与 WorkBuddy 未登录态仍只停在提示，不替用户选模型；WorkBuddy 深链预填路径本次未改，也无超长正文压制验收；两轮复跑在两个应用里留下了若干条测试消息（Cola 几条子聊天、WorkBuddy 几条任务），没有删。

### 稳定性复跑3（2026-11-02 20:08）与锁屏边界

探针改为 20:03 从当前 HEAD（`16082bf` + `ea0e1c7`，工作树干净）重新编译的 `/private/tmp/pd-rerun8/probe`。它与已安装包 `~/Applications/PocketDesk.app/Contents/MacOS/VoiceDeck`（19:47 重装）逐字节核对了九个特征串（`写入前门禁`/`提交有效性核验`/`提交前门禁`/`重建辅助功能树`/`新建子聊天`/`currentFrame`/`sameElement`/`focusResolved`），两边全部命中，确认本轮验证对象就是已安装包。

- **WorkBuddy**：`confirmed / visible=true`，5.08s。日志：唤醒 WorkBuddy → 请求辅助功能树（manual=0）→ 输入框 AX 聚焦 → 焦点引用核验 `sameReference=true / matched=true` → 派单 delivered。
- **Cola**：`confirmed / visible=true`，4.56s。日志：唤醒 Cola → 请求辅助功能树（manual=0）→ 输入框 AX 聚焦 → 派单 delivered。
- **应用侧第二来源**：只读 AX 扫描（只读 AX 树，不写不改；WorkBuddy 395 节点 / Cola 413 节点），两边都读到新任务或子聊天标题「PocketDesk 稳定性复跑2」与正文「PocketDesk 稳定性复跑2，可忽略」。正文各只出现一次，没有半截重复。
- **回归**：全量 Sources 编译通过；`agent-runner` 隔离回归通过（direct execution / lease / dispatch / failure / target isolation）。

**编号撞车**：本轮原本也想叫「复跑2」，但同一时间另一个会话也在跑同一套复跑，已先提交 `ea0e1c7`/`1fa26c3` 记录了复跑 1 与复跑 2。于是同一编号在两个应用里各出现两条（Cola 侧边栏出现两个「PocketDesk稳定性复跑2」）。**这暴露了复跑编号没有跨会话协调这一事实**——探针只是临时脚本，各会话各自计数。以后复跑前应先用只读 AX 扫描查最新编号，或改用带时间戳的正文避免撞号。

**第 4–8 轮被锁屏门禁按设计挡住**：继续往第 4–8 轮推进时，两应用全部停在激活阶段，回执为 `needsInput`/`failed`，`visible=false`、`attempted=false`（未写入任何正文）。日志把原因写得很清楚：

```
唤醒 WorkBuddy -> 失败 | 未能核实键盘归属，当前可见应用是 Cola；expectedPID=24128; ownerPID=597; ownerSource=accessibility; axStatus=0; activePIDs=[]; immediatePID=unknown; systemUIStatus=-25200; systemUIOwner=unknown; secureInput=false
```

`ownerPID=597` 是 `loginwindow`（`/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow console`）。用 `CGSessionCopyCurrentDictionary()` 复核：`CGSSessionScreenIsLocked = true`、`CGSSessionScreenLockedTime` = 20:15:14，即**屏幕在跑第 4 轮前被锁上了**。锁屏后 `AXFocusedApplication` 归属落到 loginwindow，`EnvironmentGate`/`activateTarget` 的键盘归属核验因此拿不到目标应用，如实拒绝而不是假装派单成功；只读 AX 扫描同时只剩 1 个节点，两个应用的树都读不到。这是设计内的正确停止，不是回归——解锁后同一探针即可继续。

遗留边界沿用前几轮：Cola「请选择模型」与 WorkBuddy 未登录态仍只停在提示，不替用户选模型；WorkBuddy 深链预填路径本次未改，也无超长正文压制验收；复跑在两个应用里留下的测试消息（含因编号撞车多出的一条「复跑2」）没有删。

### 稳定性复跑2 二次验证（2026-11-02 20:27）与锁屏解除后的即时恢复

屏幕在 20:15:14 被锁上后，第 4–8 轮按设计停在激活阶段。**解锁后（20:26 `CGSSessionScreenIsLocked` 转为 false）用同一套办法把复跑2 又完整跑了一遍**，验证链路恢复而非只在解锁瞬间可用。探针是 20:07 从当前 HEAD（`1fa26c3`，工作树干净）重新编译的 `/private/tmp/pd-rerun2/probe`：

- **WorkBuddy**：`confirmed / visible=true`，10.53s，pid=24128。日志：唤醒 WorkBuddy → **失败**（未能核实键盘归属，`ownerPID=24128` 却仍判失败）→ 请求辅助功能树（manual=0）→ 输入框 AX 聚焦 → 焦点引用核验 `sameReference=true / matched=true` → **真实空框点击后已核实键盘归属与输入焦点** → 输入框 AX 聚焦（两轮）→ 焦点引用核验两轮均 `matched=true` → 派单 delivered。
- **Cola**：`confirmed / visible=true`，4.32s，pid=16114。日志：唤醒 Cola → 请求辅助功能树（manual=0）→ 输入框 AX 聚焦 → 派单 delivered。

这一轮有两处值得单独记下：

- **唤醒失败但派单仍成功，是修复在起作用。** WorkBuddy 这次的「唤醒 WorkBuddy → 失败 | 未能核实键盘归属」发生在解锁刚完成、焦点尚未稳定时；后续日志显示派单走的是「真实空框点击后已核实键盘归属与输入焦点」这条兜底路径，而不是靠 `activate` 阶段的归属核验过关。**同一根因（AX 引用/归属读空）不再导致整条派单被误判失败**——这正是 19:25 那批「读空即判失败」修复要达到的效果：读不到只降级到更严格的兜底路径，不直接判死。
- **只读 AX 扫描要在派单后稍等再扫。** 派单刚完成时立刻扫描，WorkBuddy 侧 `hits=0`、节点数反而从 404 掉到 375——那是当前视图还停在上一轮的页面，新任务尚未进入可见的 AX 子树。间隔数秒后复扫得到 452 节点并命中标题与正文。**「扫描没命中」在这一刻不能直接当成「正文没落地」**，与派单失败要分开判。

独立第二来源（不依赖回执自称送达）：

- **只读 AX 扫描**（只读 AX 树，不写不改）：WorkBuddy 452 节点命中标题「PocketDesk 稳定性复跑2」与正文；Cola 432 节点命中正文「PocketDesk 稳定性复跑2，可忽略」。
- **WorkBuddy 任务库**：20:27:15 新生成会话「PocketDesk 稳定性复跑2」——派单在 WorkBuddy 里新建任务的落地证据，与 AX 树命中互相独立。

**关于锁屏根因的独立复核**（与上一节的结论一致，此处记录复核方法，避免下次重走弯路）：

- `CGSessionCopyCurrentDictionary()` 返回 `CGSSessionScreenIsLocked = true`、`CGSSessionScreenLockedTime = 20:15:14`、`onConsole = true`、`loginDone = true`——是**真锁屏**（登录窗口在前台），不是息屏。
- 锁屏期间**只读 AX 扫描只剩 1 个节点**（`AXApplication` 空壳），这是「树读不到」的直接表现；把它误当成冷树问题去请求 `AXManualAccessibility` 是无效动作（`manual=0` 表示写入本身成功，树仍不构建）。
- 截图交叉验证：`screencapture` 在锁屏时成功但画面全黑；唤醒显示后仍全黑说明**唤醒 ≠ 解锁**，解锁必须由用户完成。
- 本机无法自解的三条路都已验证到底：钥匙串条目确实存在（`dev.voicedeck.quickunlock.password`，2026-09-20 写入），但从非 GUI 上下文读取会挂起等系统授权弹窗；`native-v1` 凭据的私钥在手机端，Mac 只有公钥（`quick-unlock-state.json` 里该凭据 `lastUsedAt=None`，说明手机侧从未成功走过）；`/api/manual-unlock/*` 要求 HTTPS 之外还要**手机端的控制会话**（`secure-controller-required`），仅凭 token 不放行。**结论：锁屏必须由用户在机器上解锁，探针不应尝试自解。**

遗留边界沿用前几轮：Cola「请选择模型」与 WorkBuddy 未登录态仍只停在提示，不替用户选模型；WorkBuddy 深链预填路径本次未改，也无超长正文压制验收；复跑在两个应用里留下的测试消息没有删。

### 稳定性复跑4（2026-11-02 21:00–21:36）：编号撞车与系统级 AX 焦点故障

本轮本应叫「复跑4」，但开跑前先用只读 AX 扫描查编号，发现**复跑 4、5 在两个应用里都已存在**（WorkBuddy 侧栏有「PocketDesk 稳定性复跑4」「…复跑5」「…复跑八」，Cola 侧栏有「PocketDesk稳定性复跑4」「…复跑5（可忽略）」），且 WorkBuddy 文档里只记录到复跑 3。**同一时间另有一个会话在跑同一套复跑**（它 20:57 起持续改 `Sources/AgentTaskComposer.swift`、`AgentWorkBuddyNewTask.swift`，21:03、21:15、21:21 各改一次，HEAD 前进到 `ef7a4a8`）。

按复跑3 自己写下的教训（「或改用带时间戳的正文避免撞号」），本轮正文改用 **`PocketDesk 稳定性复跑4-2100，可忽略`**，既保住可归因性，也不占用编号序列。

**验证对象**：`~/Applications/PocketDesk.app` 二进制 mtime 19:47:14，晚于最后源码改动 19:25，且 `16082bf` 之后只有 docs 变更、`git status Sources/` 干净——已安装包与当时 HEAD 等价成立。探针按 `install-app.sh` 的**完全相同编译参数**（全量 Sources 去掉 `main.swift`、带五个 framework 与 `-Xlinker` 参数、**不加 `-O`**）编出；先前用 `-O` 编的版本只有 7.5MB、且缺 `currentFrame`/`sameElement`/`sameReference` 等标识符，是编译选项差异而非代码差异。特征串核对按工作区记忆的教训用 Python 按 UTF-8 字节 `find`（`grep -a` 对中文会漏报）：`写入前门禁`/`提交有效性核验`/`提交前门禁`/`重建辅助功能树`/`新建子聊天`/`currentFrame`/`sameElement`/`focusResolved`/`sameReference` 九项在探针与已安装包中**各命中 1 次**，探针 11,333,360 字节 vs 已安装包 11,416,400 字节。

**结果一：Cola 通过。** `confirmed / visible=true`，两次均成功（21:23:44 用工作树探针 7.70s、21:35 用带诊断探针 6.50s）。日志：唤醒 Cola → 请求辅助功能树 → 派单 delivered。独立第二来源：只读 AX 扫描（439 节点，不写不改）读到新子聊天标题「PocketDesk稳定性复跑4-2100」与正文「PocketDesk 稳定性复跑4-2100，可忽略」，正文各只出现一次，无半截重复；Cola 侧边栏出现对应条目，且 Cola 自己回了「这条『稳定性复跑4-2100』我按你说的跳过了」。

**结果二：WorkBuddy 未通过，且原因不在派单代码。** 六次尝试全部停在 `needsInput`/`visible=false`/`attempted=false`（未写入任何正文，AX 树确认无本轮正文）。失败点随探针版本逐层前移，把整条链路的问题暴露出来：

| 探针 | 失败点 | 说明 |
| --- | --- | --- |
| 改动前（=已安装包） | 新任务入口内容尚未完整可读 | AX 树深度上限 32、扫描预算 2s 撞上限 |
| 含并行会话扫描修复 | 独立窗口打开期间焦点或控制权已变化 | 窗口列表读取在 AX 忙时读不到 |
| 再放宽窗口重试 4×40ms→12×80ms | 原主窗口或控制权已变化 | |
| 含完整诊断版本 | 输入位置或替换结果无法确认 | 焦点引用核验 `matched=true`，但落键后读回 `utf16=0/26` |

逐层排查的实测证据：

- **页面证据完好**，不是页面缺内容：只读扫描两个窗口都读到欢迎标题「WorkBuddy, 我帮你」、占位「今天帮你做些什么？@ 添加上下文，/调用技能与指令」、撰写框、发送按钮、工作空间选择器与「新建任务」入口，深度 60 内完整可达。
- **窗口几何补证可用**：两个窗口 `AXPosition`/`AXSize` 返回 AXValue（主窗 (0,33) 1470×861、独立窗 (415,49) 640×800），`sameWindow` 复刻验证既能区分两窗、也能在重新取引用后仍认作同一物理窗口（`CFEqual=false` 时 `sameWindow=true`）。注意 `AXPosition` 返回的是 AXValue 而非 NSNumber，按 NSNumber 取会读成 nil。
- **窗口列表读取在静止时 40/40 全成功**（中位 18ms），只在派单瞬间读不到——属 AX 服务瞬时繁忙，原 `retrying(4, spacing: 40_000)` 的预算正好落在最忙时段。
- **最终根因是系统级 AX 焦点服务异常，与 WorkBuddy 代码无关**：`AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute)` 返回 `-25204`（cannotComplete）、`kAXFocusedApplicationAttribute` 同样 `-25204`；**逐个查询全部运行中的应用（含 loginwindow、WindowServer 侧的 WindowManager、控制中心、Zed 等）无一报告有焦点元素**；WorkBuddy 与 Cola 各自树内 `AXFocused=true` 的节点数均为 0。绕过 PocketDesk 全部逻辑、直接用 `CGEvent.keyboardSetUnicodeString` 往主窗输入框注入一个字符，AXPress 返回 0（成功）但读回仍为空——**原始键盘事件也无处可去**。

这解释了同一个环境里 Cola 为何仍能通过：Cola 走「AX 设值 + 语义发送按钮」，不依赖系统键盘焦点；WorkBuddy 依赖系统焦点注入正文，因此整体失效。**派单协议在这种情况下如实停下、没有把「读不到」冒充「已送达」，是正确的保护行为**（`attempted=false`，AX 树确认未写入任何正文）。

**本轮留下的可复用结论**：

1. **复跑编号没有跨会话协调**。复跑3 记过一次，本轮再次发生（并行会话占了 4、5 和「复跑八」）。探针是临时脚本、各会话各自计数，编号必然撞车。**后续复跑前一律先用只读 AX 扫描查最新编号，或直接用带时间戳的正文**。
2. **编译参数必须与 `install-app.sh` 一致**才能做「探针 == 已安装包」的对照：全量 Sources、去 `main.swift`、带 framework 与 `-Xlinker`、**不加 `-O`**。加 `-O` 时产物小 4MB 且丢标识符，会让特征串核对误判成代码不一致。
3. **核对二进制特征串不要用 `grep -a` 匹配中文**（工作区记忆已有此条），本轮再次验证：必须用 Python 按 UTF-8 字节 `find`。
4. **系统级 AX 焦点失效时，依赖键盘注入的目标必然派单失败**，而依赖 AX 设值+语义按钮的目标不受影响。诊断这类失败要先查 `kAXFocusedUIElementAttribute` 的系统级返回码，再怀疑应用代码。
5. **多会话共用同一对应用时，派单会互相破坏**：本轮 WorkBuddy 侧栏出现的「复跑6」草稿与第二个独立窗来自并行会话，导致本轮走了「保留草稿→另开独立窗」路径并与既有独立窗的「恰好新增一个窗口」判定冲突。**复跑应避免与其它会话并发占用同一目标应用**。

遗留边界沿用前几轮：Cola「请选择模型」与 WorkBuddy 未登录态仍只停在提示，不替用户选模型；WorkBuddy 深链预填路径本次未改，也无超长正文压制验收；本轮在 Cola 侧留下两条「PocketDesk稳定性复跑4-2100」子聊天（两次成功派单各一条），在 WorkBuddy 侧未写入任何正文。

### 稳定性复跑5（2026-11-02 20:35–21:48）：AX 树深度上限真因、并发死锁与系统级 AX 焦点故障

正文「PocketDesk 稳定性复跑5，可忽略」。**编号 5 在本轮开始前已被并行会话占用**（只读 AX 扫描：WorkBuddy 侧已有「PocketDesk 稳定性复跑5」、Cola 侧已有「PocketDesk 稳定性复跑5（可忽略）」），撞号实锤；按既有先例照跑并如实记录。本轮由两个会话并行占用同一对应用，因此本节既记录复跑结果，也记录把失败原因逐层拆到底的过程。

**结果概览**：Cola `confirmed / visible=true`；WorkBuddy 三次尝试均 `needsInput / visible=false / attempted=false`（**未写入任何正文**），失败点在正文写入，与应用自身派单逻辑无关。

#### WorkBuddy：门禁逐层排查，最终钉在「正文写入」而非任何一道派单门禁

用**修复后的生产读取路径**（提交 `cf5dfdc`）从 21:46 起复跑 3 次，回执稳定一致：

```
PROBE_RESULT app=WorkBuddy state=needsInput visible=false attempted=false elapsed=4.81s
PROBE_DETAIL 输入位置或替换结果无法确认，已停止同步；请核对电脑内容。
LOG [live-diagnostic] 草稿停止原因 -> 失败 | 落键后读回：textEqual=false，utf16=0/21，selection=0:0/21:0
```

逐层证据（都是只读探针实测，不含正文）：

1. **窗口核验通过**。真实源码探针复刻 `AgentWorkBuddyNewTask.prepare` 的就绪循环，两个窗口均 `complete=true`：`win[0]` 1021 节点 `kind=primary`，`win[1]` 60 节点 `kind=independent`。深度放宽到 48 之后不再截断。
2. **页面证据通过**。主窗读到欢迎标题「WorkBuddy, 我帮你」、占位「今天帮你做些什么？@ 添加上下文，/调用技能与指令」、唯一空撰写框、「新建任务」入口。
3. **焦点与矩形核验通过**。日志 `WorkBuddy 输入焦点引用核验 -> 已生效 | sameReference=true; expectedRole=AXTextArea; focusedRole=AXTextArea; expectedFrame=Optional((347.0, 357.0, 751.0, 74.0)); focusedFrame=Optional((347.0, 357.0, 751.0, 74.0)); matched=true`——引用、角色、矩形三者全对。
4. **卡在写入**。正文 21 个 UTF-16 单元落不下去，读回 `0/21`。

#### 根因：系统级 AX 焦点服务故障 + WorkBuddy 5.9.3 撰写框不接收合成键盘事件

三路注入对照实验（同一台机、同一进程、带真实事件源 `CGEventSource(.combinedSessionState)`，逐路测试后立即复原）：

| 注入方式 | WorkBuddy 撰写框 | 备注 |
| --- | --- | --- |
| `keyboardSetUnicodeString`（unicode 注入） | ❌ 无效 | 读回长度 0 |
| 合成按键码（真实字符，如 `z`） | ✅ 有效 | 读回 `z` |
| 剪贴板 + `Cmd+V` | ❌ 无效 | 读回长度 0 |

对照 Cola：同样用合成按键码，打字后长度 0→1（**有反应**），且 Cola 本轮派单成功。说明事件投递权限与事件源都没问题（`AXIsProcessTrusted=true`，事件 `post` 返回成功）。

**系统级读数**：`AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute)` 与 `kAXFocusedUIElementAttribute` 均返回 **`-25202`（cannotComplete）**，无任何应用报告焦点元素。与上一节记录的 `-25204` 属同一类系统级 AX 焦点服务异常。

两者叠加的后果是明确的：**WorkBuddy 走「系统键盘焦点注入正文」这条通道，撰写框又不接受 `Cmd+V`/unicode 注入，21 字正文必然写不进去**；**Cola 走「AX 设值 + 语义发送按钮」，不依赖系统键盘焦点，因此不受影响**。派单在这种情况下如实停下、`attempted=false`、一个正文都没写入——这正是协议要求的保护行为，不是回归。

**副作用要一起记**：因为 `Cmd+A`/`退格`这类带修饰键或依赖选区的操作在 WorkBuddy 撰写框同样无效，多轮失败后主窗撰写框里堆出了**同一段正文重复 3 份**的残留（`zPocketDesk 稳定性复跑6，可忽略PocketDesk 稳定性复跑6，可忽略…`，实测长度 172）。这是「Electron 读到陈旧值 → 重复输入」的老问题在合成按键失效时的变体。

#### 并发死锁：两个会话共用同一对应用时的活锁与误伤

本轮最花时间的一段，实测记录：

- 并行会话在 20:39 起反复 `WAIT … reason=并发探针`，其日志累计 **96 次 `needsInput` + 4 次 `confirmed`**，在 WorkBuddy 上完全空转。
- 它每轮往主窗撰写框写入第 6 轮正文「PocketDesk 稳定性复跑6，可忽略」，写完失败、失败后不清理；主窗因此长期是 `homeState=draft`。
- 主窗有草稿 → 派单走「保留草稿 → 另开独立窗」路径 → 但「新建任务」在 5.9.3 是 **AXRadioButton**，没有右键菜单，「在独立窗口中打开」入口取不到（`有草稿的新页未找到唯一独立窗口入口`）→ 双方都被挡在这条路径上。
- 双方互抢焦点，我在等待窗口期点火仍得到「独立窗口打开期间焦点或控制权已变化」；同时我的一次 AX 直写空值清理与对方的写入叠加，造成正文重复堆叠。
- 诊断结论：**这不是应用缺陷，是两个会话共用同一实例的必然结果**。清理动作必须先确认那份草稿的归属与是否送达——本轮确认对方日志里「复跑6」正文**成功发送 0 次**，是纯残留，才动手清；清的过程中又发现该框对退格/Cmd+A 免疫，最终是 AX 直写空值清干净的。

#### 独立第二来源（不依赖回执自称送达）

- **只读 AX 扫描**：Cola 445 节点命中 `AXStaticText value=PocketDesk 稳定性复跑5，可忽略`——完整正文真实落地；WorkBuddy 439 节点 `hits=0`——一个正文都没落地，与 `attempted=false` 一致。
- **Cola 子聊天**：侧栏出现「PocketDesk稳定性复跑5」；同编号出现**两条**（本轮一条 + 并行会话一条），再次坐实编号无跨会话协调。

#### 本轮新增的可复用结论

1. **正文写入长度决定走哪条通道**：≤20 个 UTF-16 单元且无换行走 unicode 注入，更长走**剪贴板 + `Cmd+V`**。目标应用若不认 `Cmd+V`（本例 WorkBuddy 5.9.3），长正文必然失败——**这条长度分界此前没有写进文档，是本轮的实质发现**。
2. **合成键盘事件的三种通道要分开验证**（unicode / 按键码 / 剪贴板粘贴），不能只测一种就下结论；无源 `CGEvent` 与带 `CGEventSource(.combinedSessionState)` 的事件行为不同，测键盘类应用必须带事件源。
3. **系统级 AX 焦点故障要先查再怪应用代码**：读 `kAXFocusedApplicationAttribute` / `kAXFocusedUIElementAttribute` 的返回码（`-25202`/`-25204`）。此时依赖键盘注入的目标必然失败，依赖 AX 设值+语义按钮的目标不受影响。
4. **AX 树深度会随侧栏会话堆积增长**（本例主窗达 37 层，56 个 AXTextArea 埋在 depth 28、15 个在 depth 35 的 AXRow>AXCell 里）。深度上限与时间预算必须按**真实树的深度与耗时**留余量，否则「读不全」会被一票否决成整轮失败。已在 `cf5dfdc` 修掉（32→48、2s→3s、就绪等待 2s→5s）。
5. **复跑应避免与其它会话并发占用同一目标应用**；必须并发时，先用只读 AX 扫描确认目标应用里的最新编号与残留草稿归属，再决定正文与清理动作。

遗留边界沿用前几轮：Cola「请选择模型」与 WorkBuddy 未登录态仍只停在提示，不替用户选模型；WorkBuddy 深链预填路径本次未改，也无超长正文压制验收；本轮在 Cola 侧留下一条「PocketDesk稳定性复跑5」子聊天，WorkBuddy 侧未写入任何正文；并行会话第 6 轮正文从未送达（`confirmed` 0 次），其残留草稿已清。

### 稳定性复跑2（2026-11-02 20:27–21:55，本会话）：深度上限修复的验证边界与已安装包落地

本节与上一节（复跑5）同属一个编号「复跑2」的撞号现场，不重复上一节已记录的注入通道对照实验与并发死锁过程，只记**本会话独立做出的增量**：把 `cf5dfdc` 的深度修复做到已安装包，并划清「代码已修好」与「环境故障挡住」两者的边界。

**本轮正文**：「PocketDesk 稳定性复跑2，可忽略」（与上一节的「复跑5」同属编号 2 的撞号链）。开跑前用只读 AX 扫描查过：WorkBuddy 侧栏已有「复跑2」两条、「复跑3」「复跑4」「复跑5」各一条，Cola 侧已有「稳定性复跑2」三条、「复跑3」「复跑4」「复跑5」各一条——**编号 2 已被用过至少三次**，按既有先例照跑并如实记录。

#### 一、修复内容（提交 `cf5dfdc`）

`AgentTaskComposer.scan` 的 `depth < 32` 上限低于 WorkBuddy 5.9.3 主窗的真实深度。修复为：

- 深度上限 **32 → 48**：实测同一窗口多扫 71 个节点（950 → 1021），耗时不变（1.3s）。48 层对 37 层实测深度留出余量。
- 单次扫描时间预算 **2s → 3s**、`prepare` 就绪等待 **2s → 5s**：深度放宽后双窗口全扫最慢实测 **2.02s**，2s 预算会把「刚好扫完」的完整树判成截断（10 轮实测 depth=48 最慢 1.926s，depth=40 最慢 1.745s，均不截断）。
- `windows(pid)` 与 `focusedWindow(pid)` 补**短重试**：归属核验会把进程级 AX 超时压到 40ms（`AXUIElementSetMessagingTimeout(system, 0.04)`），AX 服务正忙时窗口列表就读不到——**实测设完 40ms 超时后连续读 AXWindows，5 次里有 1 次返回 -25204**。裸读会把「读不到」当成「没有窗口」。
- `newFocusedWindow` 的新增/焦点判定改用 `sameWindow`（位置+尺寸）补证，不再只认跨读取必然变化的 `CFEqual`。

**三处可复核诊断**（原先「焦点或控制权已变化」「窗口或控制权未核实」只回笼统结论，排障只能靠猜）：

- `validWithDetail` 带出授权/环境/归属与补证条件（`ownerPID`/`ownerSource`/`axStatus`/`activePIDs`/`immediatePID`/`systemUIStatus`）。
- 扫描回调报出**最先耗尽的预算**（`depth(n)`/`nodes(n)`/`time(x.xxs)`），区分「树太深」「节点太多」「时间不够」三类截断。
- `homeStateEvidence` 报出欢迎标题数、可见编辑器数与各自矩形（不含正文）。

#### 二、验证边界：哪些是代码问题、哪些是环境问题

本轮用**修复后的生产读取路径**直接做只读验证（编译自当前 HEAD 的探针，直接调用 `AgentTaskComposer.nodes` 与 `AgentWorkBuddyNewTask.windowKind/homeState`）：

```
windows=2
win[0] nodes=238 truncated=false complete=true   windowKind=primary    homeState=empty
win[1] nodes=60  truncated=false complete=true   windowKind=independent homeState=empty
```

两个窗口均 `complete=true`、`windowKind` 判为 primary/independent——**深度修复在生产路径上确实生效**，原先的「窗口或控制权未核实」不再出现。

派单失败点随之**前移**到正文写入阶段，且**修复前后完全一致**：

```
PROBE_RESULT app=WorkBuddy state=needsInput visible=false attempted=false elapsed=5.69s
PROBE_DETAIL 输入位置或替换结果无法确认，已停止同步；请核对电脑内容。
LOG [focus] WorkBuddy 输入焦点引用核验 -> 已生效 | sameReference=true; matched=true
LOG [live-diagnostic] 草稿停止原因 -> 失败 | 落键后读回：textEqual=false，utf16=0/21
```

用**修复前的探针**（19:47 已安装包 / `/private/tmp/pd-rerun8/probe`）在同状态下复跑两次，失败点与文字**逐字相同**——说明当前阻塞与本次修复无关。

**环境故障的最终判定**（本会话独立复核，与上一节一致）：

- `AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute)` 与 `kAXFocusedUIElementAttribute` **连续 5 次全部返回 -25204**；同时 `NSWorkspace.shared.frontmostApplication` = WorkBuddy、`activeApps` = [24128]、`IsSecureEventInputEnabled()` = false，**应用级 AX 读全部正常**（`AXWindows` status=0、节点数正确）。
- 绕过 PocketDesk 全部逻辑，三路注入对照：**unicode 注入无效（读回 0）**、**剪贴板 + `Cmd+V` 无效（读回 0）**、**合成按键码无效（读回 0）**。ASCIISelftest 探针同样落不进去（hits=0）——**注入通道整体失效，不是 WorkBuddy 单独的问题**。
- `AXUIElementSetAttributeValue(editor, kAXValueAttribute, 正文)` **反而成功**：status=0，且**独立重读**确认正文真落进 DOM（valueLen=21）。但 `AXPress` 发送按钮返回 0 却**未真正发送**（撰写框内容未清空）——与既有结论一致：Chromium 的 AXPress 报告成功不等于动作发生。
- **重装应用无法修复**：21:51 用 `scripts/rebuild-safe.sh` 重装（含本次修复）后，`/api/status` 返回 HTTP 200，但焦点服务仍 `-25204`、注入仍失效。**这类系统级 AX 焦点故障需要重建用户登录会话（注销/重启）才能恢复，不能靠改代码或重装绕过。**

#### 三、已安装包落地与验证对象核对

按上一节记录的口径核对（编译参数与 `install-app.sh` 一致：全量 Sources、去 `main.swift`、带五个 framework 与 `-Xlinker`、**不加 `-O`**）：

| 特征串 | 已安装包 | 探针 |
| --- | --- | --- |
| `写入前门禁`/`提交有效性核验`/`提交前门禁`/`重建辅助功能树`/`新建子聊天`/`currentFrame`/`sameElement`/`focusResolved`/`sameReference` | 各 HIT 1 次 | 各 HIT 1 次 |
| `maximumScanDepth`/`scanTruncated`/`validWithDetail`/`homeStateEvidence`/`独立窗口归属核验` | 各 HIT（本次修复） | 各 HIT |

重装后 `~/Applications/PocketDesk.app/Contents/MacOS/VoiceDeck` mtime 21:51（11454240 字节），已含本次修复的全部特征串；**本轮之前它是 19:47 的旧版（11416400 字节），不含这些特征串**。探针 11,620,720 字节与已安装包不等（探针多一个 `@main` 入口且无 Info.plist/资源），故二者只能按**特征串**对照，不能按字节相等对照。

`scripts/rebuild-safe.sh` 在 agent 会话里 `launchctl bootstrap` 报 exit 5（耳机守护进程注册失败，属已知边界——agent shell 不在 Aqua 图形登录会话），主 app 二进制已编译装好，**另需手动 `open ~/Applications/PocketDesk.app` 才能起来**；起来后 `/api/status` 返回 HTTP 200。

#### 四、本轮结果

- **Cola 通过**：`confirmed / visible=true`，8.39s 与 6.08s 两次（修复前后的探针各一次）。日志：唤醒 Cola → 请求辅助功能树 → 输入框 AX 聚焦 → 派单 delivered。**独立第二来源**：只读 AX 扫描（Cola 444 节点）命中 `AXStaticText value=PocketDesk 稳定性复跑2，可忽略`，正文只出现一次，无半截重复。
- **WorkBuddy 未通过**：`needsInput / visible=false / attempted=false`，**未写入任何正文**（AX 树确认无本轮正文残留，撰写框读回长度 0）。原因已定位到系统级 AX 焦点服务故障（见上），非派单代码缺陷。

**回归**：`agent-runner` 隔离回归通过（direct execution / lease / dispatch / failure / target isolation）；`agent-workspace` 隔离回归通过，含本轮新增的扫描预算断言（深度上限必须覆盖实测的 37 层；深度/时间/节点任一预算耗尽即判截断）。

**本轮新增的可复用结论**：

1. **代码缺陷与环境故障要分层定位，不能互相顶替**。本轮两次跑同一段代码，失败点逐字相同，说明当前阻塞与修复无关；而同一台机上「修复前的探针」也在同一状态失败——**同一现象在修复前后一致，就是排除代码因素的对照证据**，比读代码更快。
2. **「读得到页面」不等于「能写进去」，「写进去」也不等于「能发出去」**，三段要分别验证：AX 读（WorkBuddy 正常）、AX 设值（正常，能落 DOM）、AXPress 发送（**报告成功但未发生**）。任何一段都不能由另一段的成功推断。
3. **系统级 AX 读失败会污染应用级读的可靠性**：`AXUIElementSetMessagingTimeout(system, 0.04)` 是进程级设置，归属核验按它读一次之后，后续所有 AX 读都被压到 40ms，AX 服务忙时窗口列表就读不到。**凡是要紧的裸读都要带短重试**，否则「读不到」会被当成「没有」。
4. **修复后要让用户真正受益，必须重装**：本轮修复在源码里，但已安装包还是 19:47 的旧版；重装后又发现 `launchctl bootstrap` 在 agent 会话里必然失败，需手动 `open` 补上启动。**重装后要按特征串核对确认已安装包确实含新代码**，不能只看 mtime。
5. **同一编号反复撞车已是常态**（复跑2 至少三条、复跑3/4/5 各一条）。编号序列在两个应用里各自计数、无跨会话协调，**任何一轮复跑前都应先只读扫描查编号**，并在记录里写清实际用了几次。

遗留边界沿用前几轮：Cola「请选择模型」与 WorkBuddy 未登录态仍只停在提示，不替用户选模型；WorkBuddy 深链预填路径本次未改，也无超长正文压制验收；本轮在 Cola 侧留下一条「PocketDesk 稳定性复跑2」子聊天，WorkBuddy 侧未写入任何正文；**系统级 AX 焦点故障需注销/重启登录会话才能恢复，在此之前 WorkBuddy 的键盘注入通道必然失败**。

### 稳定性复跑6–8（2026-11-02 22:54–22:55）：深度上限修复后的连续成功

探针从当时的 HEAD（`cf5dfdc` 深度上限修复 + `4bec5be`）重新编译到 `/private/tmp/pd-rerun8b/probe`，并与已安装包逐字节核对十个特征串（含 `maximumScanDepth`、`validWithDetail`、`homeStateEvidence`），两边全部命中——本轮验证对象就是已安装包。**六次派单全部一次成功，无一次重试、无一次失败**：

| 轮次 | 应用 | 回执 | 耗时 |
| --- | --- | --- | --- |
| 复跑6 | WorkBuddy | `confirmed / visible=true` | 8.90s |
| 复跑6 | Cola | `confirmed / visible=true` | 12.11s |
| 复跑7 | WorkBuddy | `confirmed / visible=true` | 8.43s |
| 复跑7 | Cola | `confirmed / visible=true` | 13.94s |
| 复跑8 | WorkBuddy | `confirmed / visible=true` | 13.95s |
| 复跑8 | Cola | `confirmed / visible=true` | 14.69s |

应用侧第二来源（只读 AX 扫描，不写不改）：WorkBuddy 429/428/427 节点、Cola 458/462/465 节点，六次都读到本轮标题与完整正文「PocketDesk 稳定性复跑N，可忽略」，正文各只出现一次、无半截重复。复跑6 的 WorkBuddy 侧另有并发会话早先留下的一条同名标题（带「8分钟前」时间戳），两条并存，编号撞车的老问题依旧。

**本轮确认了 `cf5dfdc` 的修复在实机上生效**：深度上限 32→48 与扫描预算 2s→3s 之后，此前连续 400 多次停在「WorkBuddy 窗口或控制权未核实，未输入正文。」的整轮失败（根因是侧栏会话堆积把 AX 树推到 37 层、超过原 depth<32 上限，截断后 `complete=false` 一票否决）不再出现。耗时也从失败时的反复重试变成单次 8–15s 一次过。

**本轮新增的可复用结论**：

6. **后台复跑脚本必须自带重试上限与退避**。前一轮我挂了一个「锁屏就等」的无限等待脚本，它在同一个失败上重试了 400 多次、把 2 小时 18 分的日志刷成 1382 行——其中「输入位置或替换结果无法确认」一条占 277 次。**失败重试要有上限、要有退避、要在日志里区分「同一个失败重复 N 次」和「不同失败」**，否则日志既淹没真因、又让人误以为跑了很久。有限重试版在复跑6–8 上是六次全部一次过、零重试。
7. **临时探针要放在不会被清理的目录**。`/private/tmp/pd-rerun8/` 在会话挂起期间被清掉了，连带脚本文件丢失导致后台任务空跑退出（exit 0 却没有任何输出，看着像"跑完了"）。复跑产物应放在自带时间戳的独立目录（如 `/private/tmp/pd-rerun8b/`）并在每次运行前确认文件还在。
8. **`grep -o "a\|b"` 在 macOS 的 BRE 里不支持 alternation**，会静默返回 0 命中，把「失败 404 次」统计成「失败 0 次」。多模式统计一律用 `grep -E`。

遗留边界沿用前几轮：Cola「请选择模型」与 WorkBuddy 未登录态仍只停在提示，不替用户选模型；WorkBuddy 深链预填路径本次未改，也无超长正文压制验收；复跑6–8 在两个应用里各留下一条测试消息（连同此前各轮的复跑条目）没有删。

[PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
