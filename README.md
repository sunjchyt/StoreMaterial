# StoreMaterial 门店素材 V0.1.6

基于 Apache-2.0 ProxyPin 的独立门店素材原型。上游固定 commit `95b4b019eded3f52430650d41066359386d6ee0a`，保留其版权和 LICENSE 及适用 NOTICE。新增代码仅处理本人或授权素材，不重放请求、不导出请求头、URL 或登录凭据。不得提交原 APK、HAR 或账号凭据。

## 构建
Actions → StoreMaterial Android → Run workflow → Artifacts → StoreMaterial-V0.1.6-debug。Debug APK 可能与 ProxyPin 包名冲突，尚未编译和真机验证。

## 功能
移动端新增门店素材入口，显式开始/停止；图片解码、动静态分类、视频连续区间完整性校验、按字节去重、HAR 导入、图片预览、分类 ZIP 导出。静态装修图仅是候选；视频暂仅显示图标，未实现视频播放。流式响应若缺少完整 body 不会自动重试。仅采用上游正常抓包机制，不绕过证书或访问限制。测试完毕关闭 VPN 并移除测试 CA。发布前需复核上游 CA 安全机制和签名。

## V0.1.1
修复 FilePicker 13 静态方法兼容性；compileSdk 37；使用 Android 默认 debug 签名；桌面显示名门店素材。应用包名仍与上游一致，尚未验证可安装性和实际采集。首轮构建失败日志中 SDK 37 为警告，静态方法错误是直接失败原因。

## V0.1.2
修复 CI 中 sdkmanager 未安装或不在 PATH 的错误。显式初始化 Android SDK，验证 API 37 的 android.jar；构建后检查 APK ZIP 完整性及签名。尚未完成该版本构建与真机测试。

## V0.1.3
根据运行 46594672229 的真实日志移除 setup-android@v3（其调用已不存在的 tools 包而失败）。直接使用 runner 预装的 cmdline-tools/latest/bin/sdkmanager；仅在缺少 API 37 时安装，并检查 android.jar。保留 APK 完整性及签名校验。该版本尚未编译和真机验证。

## V0.1.4
运行 46598699643 确认 runner 无 platforms;android-37。回退 compileSdk 36，固定 permission_handler 12.0.3 和 permission_handler_android 13.0.1，避免 Android 14.x 插件要求 SDK 37 的已知兼容问题。仅验证已安装 SDK 36，不再强制安装 SDK 37。依赖解析、构建和真机测试尚待验证。

## V0.1.5
运行 46603589317 已通过 SDK 36 验证及依赖解析，但新增模块有两处 FilePicker 13 API 类型错误。导出返回 Future<Uri?>；导入使用上游移动端同款 FilePicker.pickFile(type: FileType.any)，通过 XFile.length 与 readAsBytes 读取，先检查大小。增加新增模块静态分析步骤，提前发现 Dart 错误。实际编译及真机验证待完成。

## V0.1.6
运行 46606782359 的静态分析发现文件长度可空。明确拒绝未知长度或超限文件，并在读取后复核实际字节长度。保留静态分析、APK 校验和许可。构建及真机验证待完成。
