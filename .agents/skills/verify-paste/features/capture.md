# 捕获、来源与卡片

复制内容后可从卡片查看历史及来源，重复内容提顶并显示最新来源。

## 子功能（Sub-features）

- E2E-01 五类内容和来源顶带、图标。
- E2E-02 两个前台 App 间复制相同内容，复用同一卡片、提顶并更新来源。
- E2E-04 Space 大预览、Delete 软删除和单击选中。

## 用户入口（How to get to it）

从 CopySource 或 PasteTarget 的 Edit → Copy 复制文本。在 Paste 中通过 `⇧⌘V` 或菜单栏「呼出面板」浏览历史。

## 使用 verify 驱动

前置条件：空历史隔离实例与两个真实前台测试 App。

- E2E-01 运行 `.agents/skills/verify-paste/scripts/verify capture`，检查 `cards.json` 同时出现 text、image、files、link、color。再用 `verify manual` 打开面板，为五张卡留图并确认顶带和来源图标实际渲染。
- E2E-02 同一运行先从 CopySource 复制 alpha、beta，再由 PasteTarget 复制 alpha。检查 `history.log` 中 alpha 一直只有一条、ID 相同且最后提顶，`source_app_name` 更新为 PasteTarget。
- E2E-04 用 `verify manual` 单击一张非首卡，截图记下选中变化。按 Space，截图记录大型预览，并用 Esc 返回。按 Delete 后查看隔离库的原记录仍存在且 `deleted_at` 非空，同时卡从面板消失。

## 踩坑与注意事项（Gotchas）

真实来源切换依赖前台 PID。复制后先等记录落库，再切前台应用。数据库结果只证明内容和来源存储，渲染验收需要应用窗口证据。
