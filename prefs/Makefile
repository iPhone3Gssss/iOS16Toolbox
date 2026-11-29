include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = iOS16ToolboxPrefs

# TBRecentController 已并入主页（内联三选一），不再单独编译。
# -I.. 用于 #import "Toolbox.h"，拿 TB_VERSION_STRING 与偏好键定义。
iOS16ToolboxPrefs_FILES = TBRootListController.m TBNetworkController.m TBLogController.m TBHolidayController.m
iOS16ToolboxPrefs_CFLAGS = -fobjc-arc -I..
iOS16ToolboxPrefs_FRAMEWORKS = Foundation UIKit IOKit
iOS16ToolboxPrefs_PRIVATE_FRAMEWORKS = Preferences
iOS16ToolboxPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
