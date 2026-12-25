PROJECT_ROOT := $(CURDIR)
BUILD_DIR    := $(PROJECT_ROOT)/build

# Mac host toolchain (Objective-C via clang; avoids Swift SDK version mismatch)
CLANG      := clang
OBJC_FLAGS := -O2 -Wall -Werror -Wextra -Wno-unused-parameter -fobjc-arc -I$(PROJECT_ROOT)
MAC_FRAMEWORKS := -framework AppKit -framework CoreGraphics -framework ScreenCaptureKit \
                  -framework VideoToolbox -framework CoreMedia -framework CoreVideo \
                  -framework Metal -framework QuartzCore -framework IOSurface -framework Foundation

MAC_APP      := $(BUILD_DIR)/DrawingTablet.app
MAC_CONTENTS := $(MAC_APP)/Contents
MAC_BIN      := $(MAC_CONTENTS)/MacOS/DrawingTablet
MAC_SRCS     := mac/DisplayMath.m mac/InputInjector.m mac/ScreenStreamer.m mac/NetworkServer.m mac/main.m

# Android offline toolchain (override via environment if installed elsewhere)
JDK_HOME    ?= /opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home
JDK_BIN     := $(JDK_HOME)/bin
JAVAC       := $(JDK_BIN)/javac
KEYTOOL     := $(JDK_BIN)/keytool
SDK_ROOT    ?= /opt/homebrew/share/android-commandlinetools
BUILD_TOOLS ?= $(SDK_ROOT)/build-tools/34.0.0
ANDROID_JAR ?= $(SDK_ROOT)/platforms/android-35/android.jar
LAMBDA_JAR  := $(BUILD_TOOLS)/core-lambda-stubs.jar
AAPT2       := $(BUILD_TOOLS)/aapt2
D8          := $(BUILD_TOOLS)/d8
ZIPALIGN    := $(BUILD_TOOLS)/zipalign
APKSIGNER   := $(BUILD_TOOLS)/apksigner
ADB         ?= adb

AND_BUILD    := $(BUILD_DIR)/android
AND_KEYSTORE := $(BUILD_DIR)/debug.keystore
AND_APK      := $(BUILD_DIR)/DrawingTablet.apk
AND_SRCS     := $(wildcard android/src/com/drawingtablet/client/*.java)

TEST_BIN := $(BUILD_DIR)/test_host

.PHONY: all mac android test install run clean

all: mac android

mac: $(MAC_BIN)

$(MAC_BIN): $(MAC_SRCS) mac/DisplayMath.h mac/InputInjector.h mac/ScreenStreamer.h mac/NetworkServer.h protocol/protocol.h mac/Info.plist
	@mkdir -p $(MAC_CONTENTS)/MacOS
	cp mac/Info.plist $(MAC_CONTENTS)/Info.plist
	$(CLANG) $(OBJC_FLAGS) $(MAC_SRCS) $(MAC_FRAMEWORKS) -o $(MAC_BIN)
	codesign --force --deep --sign - $(MAC_APP)

android: $(AND_APK)

$(AND_KEYSTORE):
	@mkdir -p $(BUILD_DIR)
	$(KEYTOOL) -genkeypair -v -keystore $(AND_KEYSTORE) -storepass android -keypass android \
		-alias androiddebugkey -keyalg RSA -keysize 2048 -validity 10000 \
		-dname "CN=Android Debug,O=Android,C=US" >/dev/null 2>&1

$(AND_APK): $(AND_SRCS) android/AndroidManifest.xml android/res/values/styles.xml $(AND_KEYSTORE)
	@rm -rf $(AND_BUILD)
	@mkdir -p $(AND_BUILD)/res $(AND_BUILD)/gen $(AND_BUILD)/classes $(AND_BUILD)/dex
	$(AAPT2) compile --dir android/res -o $(AND_BUILD)/compiled_res.zip
	$(AAPT2) link -I $(ANDROID_JAR) \
		--manifest android/AndroidManifest.xml \
		--java $(AND_BUILD)/gen \
		--min-sdk-version 30 --target-sdk-version 34 \
		-o $(AND_BUILD)/base.apk \
		$(AND_BUILD)/compiled_res.zip
	$(JAVAC) -source 8 -target 8 -bootclasspath $(ANDROID_JAR):$(LAMBDA_JAR) -classpath $(ANDROID_JAR) \
		-Xlint:all,-options -Werror \
		-d $(AND_BUILD)/classes \
		$(AND_SRCS) $$(find $(AND_BUILD)/gen -name '*.java')
	JAVA_HOME=$(JDK_HOME) PATH="$(JDK_BIN):$$PATH" $(D8) --min-api 30 --lib $(ANDROID_JAR) --output $(AND_BUILD)/dex \
		$$(find $(AND_BUILD)/classes -name '*.class')
	cp $(AND_BUILD)/base.apk $(AND_BUILD)/unaligned.apk
	(cd $(AND_BUILD)/dex && zip -q -u ../unaligned.apk classes.dex)
	$(ZIPALIGN) -f 4 $(AND_BUILD)/unaligned.apk $(AND_BUILD)/aligned.apk
	JAVA_HOME=$(JDK_HOME) PATH="$(JDK_BIN):$$PATH" $(APKSIGNER) sign --ks $(AND_KEYSTORE) --ks-pass pass:android --key-pass pass:android \
		--out $(AND_APK) $(AND_BUILD)/aligned.apk
	JAVA_HOME=$(JDK_HOME) PATH="$(JDK_BIN):$$PATH" $(APKSIGNER) verify $(AND_APK)

test: $(TEST_BIN)
	$(TEST_BIN)

$(TEST_BIN): mac/tests/test_host.m mac/DisplayMath.m mac/ScreenStreamer.m mac/InputInjector.m mac/DisplayMath.h mac/ScreenStreamer.h mac/InputInjector.h protocol/protocol.h
	@mkdir -p $(BUILD_DIR)
	$(CLANG) $(OBJC_FLAGS) mac/tests/test_host.m mac/DisplayMath.m mac/ScreenStreamer.m mac/InputInjector.m $(MAC_FRAMEWORKS) -o $(TEST_BIN)

install: $(AND_APK)
	$(ADB) install -r $(AND_APK)
	$(ADB) reverse tcp:27183 tcp:27183
	$(ADB) reverse tcp:27184 tcp:27184

run: mac install
	open $(MAC_APP)
	$(ADB) shell am start -W -n com.drawingtablet.client/.MainActivity

clean:
	rm -rf $(BUILD_DIR)
