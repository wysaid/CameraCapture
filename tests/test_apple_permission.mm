/** Regression coverage for Apple camera open failures and retries. */
#include "ccap.h"
#include <gtest/gtest.h>

#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <thread>

@interface CcapMockCaptureDevice : NSObject
@end

@implementation CcapMockCaptureDevice
- (BOOL)hasMediaType:(AVMediaType)mediaType { return YES; }
- (NSString*)localizedName { return @"Mock camera"; }
- (BOOL)lockForConfiguration:(NSError**)error { return YES; }
- (BOOL)isFocusModeSupported:(AVCaptureFocusMode)mode { return NO; }
- (void)unlockForConfiguration {}
- (NSArray<AVCaptureDeviceFormat*>*)formats { return @[]; }
- (AVCaptureDeviceFormat*)activeFormat { return nil; }
@end

namespace {
std::atomic<bool> requested{false};
std::atomic<int> requestCount{0};
bool authorized = false;
int configurationDepth = 0;
int defaultDeviceLookups = 0;
bool acceptOutput = false;
OSType supportedFormat = kCVPixelFormatType_32BGRA;

void checkInChild(bool condition, const char* message) {
    if (!condition) {
        std::fprintf(stderr, "%s\n", message);
        std::_Exit(EXIT_FAILURE);
    }
}

template <class Function>
void replaceMethod(Class cls, SEL selector, Function implementation) {
    Method method = class_getInstanceMethod(cls, selector);
    checkInChild(method != nullptr, sel_getName(selector));
    method_setImplementation(method, reinterpret_cast<IMP>(implementation));
}

AVAuthorizationStatus mockAuthorizationStatus(id, SEL, AVMediaType) {
    if (authorized) return AVAuthorizationStatusAuthorized;
    return requested.load() ? AVAuthorizationStatusDenied : AVAuthorizationStatusNotDetermined;
}

void mockRequestAccess(id, SEL, AVMediaType, void (^completion)(BOOL)) {
    ++requestCount;
    requested = true;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        completion(NO);
    });
}

AVCaptureDevice* mockMissingDevice(id, SEL, AVMediaType) {
    ++defaultDeviceLookups;
    return nil;
}

AVCaptureDevice* mockDefaultDevice(id, SEL, AVMediaType) {
    return (AVCaptureDevice*)[CcapMockCaptureDevice new];
}

AVCaptureDeviceInput* mockDeviceInput(id, SEL, AVCaptureDevice*, NSError**) {
    return (AVCaptureDeviceInput*)[NSObject new];
}

void mockBeginConfiguration(id, SEL) { ++configurationDepth; }

void mockCommitConfiguration(id, SEL) { --configurationDepth; }

BOOL mockCanAddInput(id, SEL, AVCaptureInput*) { return YES; }

void mockAddInput(id, SEL, AVCaptureInput*) {}

BOOL mockCanAddOutput(id, SEL, AVCaptureOutput*) { return acceptOutput; }

void mockAddOutput(id, SEL, AVCaptureOutput*) {}

NSArray<NSNumber*>* mockVideoFormats(id, SEL) { return @[@(supportedFormat)]; }

void mockAuthorization() {
    Class deviceClass = object_getClass([AVCaptureDevice class]);
    replaceMethod(deviceClass, @selector(authorizationStatusForMediaType:), mockAuthorizationStatus);
    replaceMethod(deviceClass, @selector(requestAccessForMediaType:completionHandler:), mockRequestAccess);
}

void mockCameraSession() {
    mockAuthorization();
    replaceMethod(object_getClass([AVCaptureDevice class]), @selector(defaultDeviceWithMediaType:), mockDefaultDevice);
    replaceMethod(object_getClass([AVCaptureDeviceInput class]), @selector(deviceInputWithDevice:error:), mockDeviceInput);

    AVCaptureSession* session = [AVCaptureSession new];
    Class sessionClass = object_getClass(session);
    replaceMethod(sessionClass, @selector(canAddInput:), mockCanAddInput);
    replaceMethod(sessionClass, @selector(addInput:), mockAddInput);
    replaceMethod(sessionClass, @selector(canAddOutput:), mockCanAddOutput);
    replaceMethod(sessionClass, @selector(addOutput:), mockAddOutput);

    AVCaptureVideoDataOutput* output = [AVCaptureVideoDataOutput new];
    replaceMethod(object_getClass(output), @selector(availableVideoCVPixelFormatTypes), mockVideoFormats);
}

void disablePresetSelection(ccap::Provider& provider) {
    provider.set(ccap::PropertyName::Width, 0);
    provider.set(ccap::PropertyName::Height, 0);
}

class AppleCameraPermission : public ::testing::Test {
protected:
    void SetUp() override {
        previousStyle = ::testing::GTEST_FLAG(death_test_style);
        // Re-exec to isolate Objective-C method replacements in each test.
        ::testing::GTEST_FLAG(death_test_style) = "threadsafe";
    }

    void TearDown() override { ::testing::GTEST_FLAG(death_test_style) = previousStyle; }

private:
    std::string previousStyle;
};
} // namespace

TEST_F(AppleCameraPermission, WorkerWithoutMainRunLoopCanRetryAfterFailedOpen) {
    EXPECT_EXIT({
        @autoreleasepool {
            mockAuthorization();
            replaceMethod(object_getClass([AVCaptureDevice class]), @selector(defaultDeviceWithMediaType:), mockMissingDevice);
            AVCaptureSession* session = [AVCaptureSession new];
            Class sessionClass = object_getClass(session);
            replaceMethod(sessionClass, @selector(beginConfiguration), mockBeginConfiguration);
            replaceMethod(sessionClass, @selector(commitConfiguration), mockCommitConfiguration);

            std::thread([] {
                std::this_thread::sleep_for(std::chrono::seconds(5));
                checkInChild(false, "Camera open timed out without a main run loop");
            }).detach();
            std::thread worker([] {
                ccap::Provider provider;
                checkInChild(!provider.open("", false), "First authorization attempt should fail");
                requested = false;
                checkInChild(!provider.open("", false) && requestCount == 2, "Retry should request authorization again");

                authorized = true;
                checkInChild(!provider.open("", false) && configurationDepth == 0 && defaultDeviceLookups == 1,
                             "Missing-device failure should finish session configuration");
                checkInChild(!provider.open("", false) && configurationDepth == 0 && defaultDeviceLookups == 2,
                             "Retry after a missing device should look up the camera again");
            });
            worker.join();
            std::_Exit(EXIT_SUCCESS);
        }
    }, ::testing::ExitedWithCode(EXIT_SUCCESS), "");
}

TEST_F(AppleCameraPermission, FailedOpenPreservesCameraReopenedFromErrorCallback) {
    EXPECT_EXIT({
        @autoreleasepool {
            mockCameraSession();
            requested = true;
            acceptOutput = true;
            ccap::Provider provider;
            disablePresetSelection(provider);
            bool replacementOpened = false;
            ccap::setErrorCallback([&](ccap::ErrorCode error, std::string_view) {
                if (error == ccap::ErrorCode::DeviceOpenFailed && !authorized) {
                    provider.close();
                    authorized = true;
                    replacementOpened = provider.open("", false);
                }
            });

            checkInChild(!provider.open("", false), "The original open should fail");
            ccap::setErrorCallback(nullptr);
            checkInChild(replacementOpened && provider.isOpened(), "The replacement camera should remain open");
            provider.close();
            std::_Exit(EXIT_SUCCESS);
        }
    }, ::testing::ExitedWithCode(EXIT_SUCCESS), "");
}

TEST_F(AppleCameraPermission, FailedOutputSetupPreservesRequestedPixelFormats) {
    EXPECT_EXIT({
        @autoreleasepool {
            mockCameraSession();
            authorized = true;
            ccap::Provider provider;
            disablePresetSelection(provider);
            const auto nv12 = static_cast<double>(ccap::PixelFormat::NV12f);
            provider.set(ccap::PropertyName::PixelFormatInternal, nv12);
            provider.set(ccap::PropertyName::PixelFormatOutput, nv12);

            checkInChild(!provider.open("", false), "The first camera should reject its output");
            checkInChild(provider.get(ccap::PropertyName::PixelFormatInternal) == nv12 &&
                             provider.get(ccap::PropertyName::PixelFormatOutput) == nv12,
                         "Failed output setup should preserve both requested pixel formats");

            acceptOutput = true;
            supportedFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
            checkInChild(provider.open("", false) && provider.isOpened(), "Retry should open the camera");
            checkInChild(provider.get(ccap::PropertyName::PixelFormatInternal) == nv12 &&
                             provider.get(ccap::PropertyName::PixelFormatOutput) == nv12,
                         "Retry should negotiate the originally requested pixel formats");
            provider.close();
            std::_Exit(EXIT_SUCCESS);
        }
    }, ::testing::ExitedWithCode(EXIT_SUCCESS), "");
}
