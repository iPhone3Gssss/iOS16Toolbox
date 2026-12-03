export THEOS_PACKAGE_SCHEME = rootless

# macOS 上 dm.pl 默认用 lzma 压缩，系统一般没装这个命令；gzip 兼容性最好
THEOS_PLATFORM_DEB_COMPRESSION_TYPE = gzip

TARGET = iphone:clang:16.5:15.0
ARCHS = arm64 arm64e

INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = iOS16Toolbox iOS16ToolboxThermal
# 全部手写 hook，不用 Logos，因此也不链接 CydiaSubstrate：
# 只依赖系统库，Dopamine/ellekit 上加载成功率最高。
iOS16Toolbox_FILES = Tweak.m Toolbox.m Hooks.m HooksClock.m HooksCC.m
iOS16Toolbox_CFLAGS = -fobjc-arc
iOS16Toolbox_FRAMEWORKS = Foundation UIKit IOKit
iOS16Toolbox_LIBRARIES =

# ---------------------------------------------------------------------------
# 温控服务专用 dylib（1.7.0）
#
# 只注入 thermalmonitord，只做「不降亮度 / 不降频」两件事。
# 刻意拆成独立一份：主 dylib 链接了 UIKit，而把 UIKit 拖进系统守护进程
# 既没必要，也会平白增加崩溃面。这一份只链接 Foundation。
# 过滤器见 iOS16ToolboxThermal.plist（Executables = thermalmonitord）。
# ---------------------------------------------------------------------------
iOS16ToolboxThermal_FILES = thermal/ThermalDaemon.m
iOS16ToolboxThermal_CFLAGS = -fobjc-arc
iOS16ToolboxThermal_FRAMEWORKS = Foundation

include $(THEOS_MAKE_PATH)/tweak.mk

# ---------------------------------------------------------------------------
# 设置界面：必须是「编译型 PreferenceBundle」。
#
# 两次实测的结论（很重要，别再改回去）：
#   · 只有入口 plist、没有 bundle  → 设置里能看到条目，但点进去报
#     "There appears to be an error with these preferences!"（PSListController
#     会去 Preferences.app 自己的 mainBundle 里找 detail.plist）。
#   · 纯资源 bundle（只有 Info.plist + Root.plist，没有 Mach-O）
#     → PreferenceLoader 认为这个 bundle 不可用，**连入口条目都不显示**。
#   · 编译型 bundle（有 CFBundleExecutable + NSPrincipalClass）
#     → 和 DockController 等成熟插件一致，能显示、能打开。
# 界面内容由 TBRootListController.m 用代码构建，并在 viewDidLoad 里用
# setSpecifiers: 覆盖（这是唯一被真机验证过能渲染的路径）；
# prefs/Resources/Root.plist 只作为兜底与文档。
# 三条硬约束（1.0.3 ~ 1.0.6 反复翻车换来的）：
#   1. cell 枚举必须对：PSSwitchCell = 6（写成 3 就变成没有开关的静态文本行）；
#   2. specifier 必须给 set:/get: 真实 selector，否则开关会被渲染成灰色不可点；
#   3. 空结果绝不能缓存，否则第二次进入就是空白页。
# ---------------------------------------------------------------------------
SUBPROJECTS += prefs netd cc/cellular4g cc/cellular5g cc/vpn
include $(THEOS_MAKE_PATH)/aggregate.mk

after-install::
	install.exec "killall -9 SpringBoard"

# ---------------------------------------------------------------------------
# 关键：修正打包权限。
# 工程放在 ExFAT 盘上时，文件权限会变成 700（只有 root 可读），
# 打出来的 deb 也会带着 700 —— 而「设置」App 是以 mobile 用户运行的，
# 读不到 700 的 plist 和 bundle，于是设置里什么都不显示（插件本体也可能
# 因为 /var/jb/Library 是 700 而加载不到）。
# 这里在打包前统一改回标准权限：目录 755 / 普通文件 644 / 可执行 755。
# ---------------------------------------------------------------------------
after-stage::
	@echo ">> 修正文件权限"
	@find "$(THEOS_STAGING_DIR)" -type d -exec chmod 755 {} +
	@find "$(THEOS_STAGING_DIR)" -type f -exec chmod 644 {} +
	@find "$(THEOS_STAGING_DIR)" -type f -name "*.dylib" -exec chmod 755 {} +
	@# 设置面板的可执行文件（bundle 里除 Info.plist 外的 Mach-O）
	@if [ -f "$(THEOS_STAGING_DIR)/Library/PreferenceBundles/iOS16ToolboxPrefs.bundle/iOS16ToolboxPrefs" ]; then \
		chmod 755 "$(THEOS_STAGING_DIR)/Library/PreferenceBundles/iOS16ToolboxPrefs.bundle/iOS16ToolboxPrefs"; \
	fi
	@# 后台服务（App 联网控制）：必须是可执行的 Mach-O
	@if [ -f "$(THEOS_STAGING_DIR)/usr/libexec/ios16toolbox/tbnetd" ]; then \
		chmod 755 "$(THEOS_STAGING_DIR)/usr/libexec/ios16toolbox/tbnetd"; \
	fi
	@mkdir -p "$(THEOS_STAGING_DIR)/DEBIAN"
	@chmod 755 "$(THEOS_STAGING_DIR)/DEBIAN"
	@if [ -f "$(THEOS_PROJECT_DIR)/debian/postinst" ]; then \
		cp "$(THEOS_PROJECT_DIR)/debian/postinst" "$(THEOS_STAGING_DIR)/DEBIAN/postinst"; \
		chmod 755 "$(THEOS_STAGING_DIR)/DEBIAN/postinst"; \
	fi
	@if [ -f "$(THEOS_PROJECT_DIR)/debian/prerm" ]; then \
		cp "$(THEOS_PROJECT_DIR)/debian/prerm" "$(THEOS_STAGING_DIR)/DEBIAN/prerm"; \
		chmod 755 "$(THEOS_STAGING_DIR)/DEBIAN/prerm"; \
	fi
	@# 1.7.0：卸载后让温控服务重新加载一次（丢掉内存里的 hook）
	@if [ -f "$(THEOS_PROJECT_DIR)/debian/postrm" ]; then \
		cp "$(THEOS_PROJECT_DIR)/debian/postrm" "$(THEOS_STAGING_DIR)/DEBIAN/postrm"; \
		chmod 755 "$(THEOS_STAGING_DIR)/DEBIAN/postrm"; \
	fi
	@# 用 ldid 签名（本机 ~/bin/ldid 已是 Procursus 真 ldid v2.1.5）。
	@# ★ 绝对不要用 macOS 的 codesign：它给 arm64e 切片生成的 adhoc 签名
	@#   iOS 不认，ElleKit dlopen 会直接失败，表现就是「装好了完全没效果、
	@#   也不崩溃」。这正是 1.0.0 / 1.0.1 功能全失效的原因。
	@find "$(THEOS_STAGING_DIR)" -type f -name "*.dylib" -exec ldid -S {} \;
	@if [ -f "$(THEOS_STAGING_DIR)/Library/PreferenceBundles/iOS16ToolboxPrefs.bundle/iOS16ToolboxPrefs" ]; then \
		ldid -S "$(THEOS_STAGING_DIR)/Library/PreferenceBundles/iOS16ToolboxPrefs.bundle/iOS16ToolboxPrefs"; \
	fi
	@# 后台服务必须**带权限**签名：com.apple.CommCenter.fine-grained
	@# 这是它唯一存在的理由（设置 App 自己没有这个权限）。
	@if [ -f "$(THEOS_STAGING_DIR)/usr/libexec/ios16toolbox/tbnetd" ]; then \
		ldid -S"$(THEOS_PROJECT_DIR)/netd/entitlements.plist" "$(THEOS_STAGING_DIR)/usr/libexec/ios16toolbox/tbnetd" || \
		ldid -S "$(THEOS_STAGING_DIR)/usr/libexec/ios16toolbox/tbnetd"; \
	fi
	@# 1.10.0：控制中心模块 bundle 里的 Mach-O。它们是 bundle 主二进制
	@# （文件名没有 .dylib 后缀），会被上面「统一 644」那步降权 —— 必须改回 755
	@# 并签名，否则 SpringBoard 加载模块时直接失败（表现是磁贴点了没反应）。
	@for b in TB4GModule TB5GModule TBVPNModule; do \
	  for f in "$(THEOS_STAGING_DIR)/var/jb/Library/ControlCenter/Bundles/$$b.bundle/$$b" \
	           "$(THEOS_STAGING_DIR)/Library/ControlCenter/Bundles/$$b.bundle/$$b"; do \
	    if [ -f "$$f" ]; then \
	      chmod 755 "$$f"; \
	      ldid -S "$$f"; \
	    fi; \
	  done; \
	done
	@# 只保留 Mach-O 内嵌签名，删掉 bundle 级的资源封条：
	@# 后续 Info.plist 会被转成二进制，封条一旦对不上反而可能让 bundle 加载失败。
	@find "$(THEOS_STAGING_DIR)" -type d -name "_CodeSignature" -exec rm -rf {} + 2>/dev/null || true
