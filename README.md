# FluidBackdrop

SwiftUI + Metal 原型：选择一张图片，渲染成缓慢流动的专辑封面式背景。

- 全屏 Metal 渲染：三层旋转采样 + 噪声折皱形变 + 模糊（mipmap bias）
- 色彩处理：饱和度拉升、压暗、暗部抬升、近白软限幅、抖动去色带
- 自适应：纯黑/纯白/近均匀图片自动混入程序光斑，亮图自动加大压暗
- 换图 0.8 秒交叉淡入淡出
- 未选图时显示程序生成的流动光斑

## 构建

没有 Mac 时用 GitHub Actions 云端 Mac 构建（`.github/workflows/build.yml`）：
推送后自动编译、模拟器运行截图（提交回 `screenshots/`），并产出未签名 IPA artifact。

有 Mac 时：`brew install xcodegen && xcodegen generate` 后用 Xcode 打开
`FluidBackdrop.xcodeproj` 运行即可。
