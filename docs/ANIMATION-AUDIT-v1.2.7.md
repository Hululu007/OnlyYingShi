# v1.2.7 动画 / 加载反馈自查清单

底栏未改。已做得好的（播放 OSD、首页跟手滑动、TV 焦点、更新进度）未动。

## 本版已补

| 区域 | 原状 | 改法 |
|---|---|---|
| 页面路由 | 无 pageTransitionsTheme，各平台默认/桌面硬切 | 主题全平台 CupoPageTransitionsBuilder 淡入+上移 280ms |
| 主 Tab 切换 | IndexedStack 硬切 | CupoTabEntrance 淡入上移，内容状态保留 |
| 设置二级/宽屏分组 | if/else 硬换 | CupoFadeSlideSwitcher |
| 猫源导入/本地包/切换订阅 | _isImporting 几乎不显示，静默十几秒 | 不可关加载弹窗：转圈+阶段文案+已等待秒数，成功/失败 toast |
| 弹幕手动搜索 | 先关面板再加载，Mac 整窗灰 | 面板内转圈+加载卡，成功才关，失败留面板报错；setSheetState 守卫；全局 ErrorWidget 深色兜底不再灰屏 |
| 按钮按压 | CupoFocusableBox 无 pressed 态 | 按下缩放 0.97+变暗 110ms，一处覆盖全仓入口 |
| 搜索进行中 | 14px 小转圈+空白 | 状态行下红色细进度条 |
| 海报加载 | 占位/真图硬换 | AnimatedSwitcher 200ms 淡入 |
| 开关 | 弹幕开关红圆点压红轨道成纯红椭圆 | 去掉局部 activeThumbColor，主题白圆点+红轨道 |
| 弹窗/面板 | 默认转场 | 路由主题统一；面板保留原生滑入，加载态见上 |

## 已查、保留现状

- 详情线路加载、直播加载、首页分类骨架、配置中心启动转圈、WebView 进度条：已有反馈。
- ChoiceChip/Slider/Switch：Material 自带动画。
- SnackBar：主题浮动样式；shell toast 已 hideCurrent。

## 后续可选（未做，避免 TV 性能风险）

- 海报→详情 Hero（同名聚合 tag 冲突需先解决）
- 搜索/直播骨架屏微光（低内存 TV 需降级）
- 下拉刷新、列表增删 AnimatedList、减动效适配
