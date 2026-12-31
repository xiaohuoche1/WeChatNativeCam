#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Photos/Photos.h>
#import <ImageIO/ImageIO.h>
#include <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>

// WeChatNativeCam 微信原生相机 0.3.6
// Injects into WeChat only (com.tencent.xin, see filter plist).
//
// 0.2.0: no more UIImagePickerController jump. When WeChat is about to
// present/push its own camera page, we present an in-WeChat camera
// that looks and behaves like Apple's native Camera app:
//   - 照片 / 视频 mode strip (tap or swipe to switch)
//   - .5 / 1x / 2 / 3 lens zoom pill (real ultra-wide / wide /
//     telephoto lenses where the hardware has them, 2x is the same
//     digital crop native Camera uses), plus pinch zoom
//   - tap to focus, flash toggle, front/back flip, recording timer
//   - photo: full sensor resolution, quality prioritization, HEIF
//     when available; video: 4K when the device supports it
//   - original file saved straight to the photo album
//   - best effort hand-back to WeChat's original camera delegate so
//     it sends like a normal WeChat capture; album copy is the
//     guaranteed uncompressed path (send with "原图" ticked)
// Plus: JPEG quality forced to 1.0 inside WeChat (no re-compression).
//
// WeChat's internal camera class names change between versions, so
// detection is keyword based (camera/capture/sight/shoot, plus extra
// keywords from Settings). Debug log: WeChat Documents/WeChatNativeCam.log.

static NSString * const kWNCDomain = @"com.jiboteng.wechatnativecam";
static NSString * const kWNCPreferencesNotification =
    @"com.jiboteng.wechatnativecam/preferences.changed";

static BOOL gEnabled = YES;
static BOOL gReplaceCamera = YES;
static BOOL gForceOriginalQuality = YES;
static BOOL gSaveToAlbum = NO;   // 备份开关已删除，永不写相册
static BOOL gTryAutoSend = YES;
static BOOL gDefaultVideoMode = NO;
static BOOL gVideo4K = YES;
static BOOL gDebugLog = NO;
// 用户主动切回微信自带相机后记住这个选择：下次点拍摄直接进微信相机，
// 直到他在设置里把「使用微信自带相机」关掉。
static BOOL gUseWeChatCamera = NO;
static NSString *gExtraKeywords = @"";
static BOOL gPresentingOurCamera = NO;
static BOOL gMicHintShown = NO;
static CFTimeInterval gSuppressInterceptUntil = 0;
static AVCaptureSession *gWarmSession = nil;
static AVCapturePhotoOutput *gWarmPhotoOutput = nil;
static AVCaptureMovieFileOutput *gWarmMovieOutput = nil;
static dispatch_queue_t gWarmQueue = nil;
static AVCaptureSession *gForeignSession = nil;
// 接管时被我们停掉的微信那台 session，切回微信相机时要原样重启，
// 否则微信相机页面的预览会是黑的。
static NSMutableArray<AVCaptureSession *> *gStoppedForeignSessions;

#pragma mark - Preferences

static id WNCCopyPreference(NSString *key) {
    CFPropertyListRef value = CFPreferencesCopyAppValue(
        (__bridge CFStringRef)key, (__bridge CFStringRef)kWNCDomain);
    return CFBridgingRelease(value);
}

static BOOL WNCBoolPreference(NSString *key, BOOL fallback) {
    id value = WNCCopyPreference(key);
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : fallback;
}

static void WNCLoadPreferences(void) {
    gEnabled = WNCBoolPreference(@"enabled", YES);
    gReplaceCamera = WNCBoolPreference(@"replaceCamera", YES);
    gForceOriginalQuality = WNCBoolPreference(@"forceOriginalQuality", YES);
    gSaveToAlbum = NO;   // 备份开关已删除，永不写相册
    gTryAutoSend = WNCBoolPreference(@"tryAutoSend", YES);
    gDefaultVideoMode = WNCBoolPreference(@"defaultVideoMode", NO);
    gVideo4K = WNCBoolPreference(@"video4K", YES);
    gDebugLog = WNCBoolPreference(@"debugLog", NO);
    gUseWeChatCamera = WNCBoolPreference(@"useWeChatCamera", NO);
    id extra = WNCCopyPreference(@"extraKeywords");
    gExtraKeywords = [extra isKindOfClass:[NSString class]] ? extra : @"";
}

static void WNCPreferencesChanged(CFNotificationCenterRef center, void *observer,
                                  CFStringRef name, const void *object,
                                  CFDictionaryRef userInfo) {
    WNCLoadPreferences();
}

#pragma mark - Debug log

static BOOL gForceLogOnce = NO;
static void WNCLog(NSString *format, ...) {
    if (!gDebugLog && !gForceLogOnce) return;
    gForceLogOnce = NO;
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[WeChatNativeCam] %@", message);
    static dispatch_queue_t logQueue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        logQueue = dispatch_queue_create("com.jiboteng.wechatnativecam.log",
                                        DISPATCH_QUEUE_SERIAL);
    });
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], message];
    dispatch_async(logQueue, ^{
        NSString *documents = NSSearchPathForDirectoriesInDomains(
            NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        if (!documents) return;
        NSString *path = [documents stringByAppendingPathComponent:@"WeChatNativeCam.log"];
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!handle) {
            [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
            return;
        }
        [handle seekToEndOfFile];
        [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [handle closeFile];
    });
}

#define WNCLogAlways(...) do { gForceLogOnce = YES; WNCLog(__VA_ARGS__); } while (0)

static BOOL WNCiOS16OrLater(void) {
    static BOOL cached = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cached = ([[NSProcessInfo processInfo] isOperatingSystemAtLeastVersion:
                   (NSOperatingSystemVersion){16, 0, 0}]);
    });
    return cached;
}

#pragma mark - Audio session (录像有声音的关键)

// 微信自己从不碰 AVAudioSession，可它在放语音条、视频号、朋友圈时会把它设成
// Playback / SoloAmbient。Playback 下 AVCaptureMovieFileOutput 拿不到音频
// 连接，录出来的 mov 只有视频轨 —— 这就是「录视频没声音」的根。
// 所以每次开 session、每次按录制，都要自己把 category 抢回来。
//
// 另一条铁律：麦克风没授权时不要设 PlayAndRecord 再 setActive，那样
// setActive 会返回 -50(paramErr)，紧接着 startRunning 抛 -11800
// （「相机启动失败，这项操作无法完成」）。没权限就退回 Playback。
static BOOL WNCAudioSessionReady(BOOL activate) {
    AVAudioSession *audio = [AVAudioSession sharedInstance];
    BOOL micOK = ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]
                  == AVAuthorizationStatusAuthorized);
    NSError *error = nil;
    NSString *category = micOK ? AVAudioSessionCategoryPlayAndRecord
                               : AVAudioSessionCategoryPlayback;
    AVAudioSessionCategoryOptions options = micOK
        ? (AVAudioSessionCategoryOptionAllowBluetooth |
           AVAudioSessionCategoryOptionDefaultToSpeaker)
        : 0;
    if (![audio setCategory:category withOptions:options error:&error]) {
        WNCLogAlways(@"audio setCategory(%@) failed: %@", category, error);
        error = nil;
    }
    if (micOK) {
        // VideoRecording 这个 mode 不是必需的，但它会把音轨按录像场景
        // 做一次处理（抑制回声、对齐采样率），和外接麦也更稳。
        if (![audio setMode:AVAudioSessionModeVideoRecording error:&error]) {
            WNCLogAlways(@"audio setMode(VideoRecording) failed: %@", error);
            error = nil;
        }
    }
    if (activate) {
        if (![audio setActive:YES
                  withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                        error:&error]) {
            WNCLogAlways(@"audio setActive failed: %@", error);
            return NO;
        }
    }
    WNCLogAlways(@"audio session cat=%@ mode=%@ mic=%d active=%d",
                 audio.category, audio.mode, (int)micOK, (int)audio.isOtherAudioPlaying);
    return YES;
}

static void WNCAudioSessionRelease(void) {
    NSError *error = nil;
    [[AVAudioSession sharedInstance]
        setActive:NO
        withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
              error:&error];
    if (error) WNCLog(@"audio setActive(NO) failed: %@", error);
}

#pragma mark - Camera page detection

@class WNCCameraViewController;

static BOOL WNCIsWeChatCameraPage(UIViewController *viewController) {
    if (!viewController) return NO;
    Class ourClass = NSClassFromString(@"WNCCameraViewController");
    if (ourClass && [viewController isKindOfClass:ourClass]) return NO;
    if ([viewController isKindOfClass:[UIImagePickerController class]]) return NO;
    if ([viewController isKindOfClass:[UIAlertController class]]) return NO;

    NSString *name = NSStringFromClass([viewController class]).lowercaseString;

    NSArray<NSString *> *excludes = @[
        @"scan", @"qrcode", @"qrscan", @"voip", @"call", @"live",
        @"face", @"auth", @"ocr", @"translate", @"album",
        @"preview", @"browser", @"picker",
    ];
    for (NSString *word in excludes) {
        if ([name containsString:word]) return NO;
    }

    NSMutableArray<NSString *> *keywords = [NSMutableArray arrayWithArray:@[
        @"camera", @"capture", @"sight", @"shoot",
    ]];
    for (NSString *extra in [gExtraKeywords componentsSeparatedByString:@","]) {
        NSString *trimmed = [extra stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]].lowercaseString;
        if (trimmed.length > 0) [keywords addObject:trimmed];
    }
    for (NSString *word in keywords) {
        if ([name containsString:word]) return YES;
    }
    return NO;
}

static BOOL WNCShouldReplace(UIViewController *viewController) {
    WNCLoadPreferences();   // 设置页改了开关，下一次点拍摄就必须按新值走
    if (!gEnabled || !gReplaceCamera || gUseWeChatCamera ||
        gPresentingOurCamera) return NO;
    return WNCIsWeChatCameraPage(viewController);
}

// 我们的相机页活着的时候，进程里任何「别人」的 AVCaptureSession 都不许起，
// 否则它会把摄像头抢走，我们这边立刻中断（reason 3「相机被系统收走了」）。
// 微信自己的取景页在我们接管期间会偷偷 viewWillAppear→startRunning，
// 这就是反复出现那行提示、绿点不灭的根源。
static void *gActiveCameraRef = NULL;
static AVCaptureSession *gActiveSessionRef = nil;
static void (*gOrigStartRunning)(id, SEL) = NULL;

static void WNCBlockedStartRunning(id session, SEL _cmd) {
    // 只在「我们的相机页活着、并且我们自己的 session 已经建好」时拦别人。
    // 少了 gActiveSessionRef 非空这个条件，我们自己的 session 也会被拦掉，
    // 表现就是「相机没启动起来，把这屏截图发我」。
    if (gActiveCameraRef && gActiveSessionRef &&
        session != gActiveSessionRef &&
        [session isKindOfClass:[AVCaptureSession class]]) {
        WNCLogAlways(@"blocked foreign AVCaptureSession startRunning");
        return;
    }
    if (gOrigStartRunning) gOrigStartRunning(session, _cmd);
}

static BOOL gDumpedInterface = NO;
static void WNCDumpClassInterface(Class cls, NSString *label) {
    if (!cls) return;
    WNCLogAlways(@"=== dump %@ : %@ ===", label, NSStringFromClass(cls));
    unsigned int count = 0;
    objc_property_t *props = class_copyPropertyList(cls, &count);
    for (unsigned int i = 0; i < count; i++) {
        WNCLogAlways(@"  @property %s %s", property_getName(props[i]),
                     property_getAttributes(props[i]));
    }
    if (props) free(props);
    Method *methods = class_copyMethodList(cls, &count);
    for (unsigned int i = 0; i < count; i++) {
        WNCLogAlways(@"  - %s %s",
                     sel_getName(method_getName(methods[i])),
                     method_getTypeEncoding(methods[i]));
    }
    if (methods) free(methods);
    Ivar *ivars = class_copyIvarList(cls, &count);
    for (unsigned int i = 0; i < count; i++) {
        WNCLogAlways(@"  ivar %s %s", ivar_getName(ivars[i]),
                     ivar_getTypeEncoding(ivars[i]));
    }
    if (ivars) free(ivars);
    Protocol *__unsafe_unretained *protocols =
        class_copyProtocolList(cls, &count);
    for (unsigned int i = 0; i < count; i++) {
        WNCLogAlways(@"  protocol %s", protocol_getName(protocols[i]));
        unsigned int pcount = 0;
        struct objc_method_description *pms =
            protocol_copyMethodDescriptionList(protocols[i], YES, YES, &pcount);
        for (unsigned int j = 0; j < pcount; j++) {
            WNCLogAlways(@"    required %s %s",
                         sel_getName(pms[j].name), pms[j].types);
        }
        if (pms) free(pms);
        pms = protocol_copyMethodDescriptionList(protocols[i], NO, YES, &pcount);
        for (unsigned int j = 0; j < pcount; j++) {
            WNCLogAlways(@"    optional %s %s",
                         sel_getName(pms[j].name), pms[j].types);
        }
        if (pms) free(pms);
    }
    if (protocols) free(protocols);
}

static void WNCDumpCameraPageOnce(UIViewController *page) {
    if (gDumpedInterface || !page) return;
    gDumpedInterface = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    WNCDumpClassInterface([page class], @"camera page");
    for (NSString *key in @[@"delegate", @"cameraDelegate",
                            @"captureDelegate", @"sightDelegate"]) {
        @try {
            id delegate = [page valueForKey:key];
            if (delegate) {
                WNCDumpClassInterface([delegate class],
                    [NSString stringWithFormat:@"camera page %@", key]);
            }
        } @catch (__unused NSException *exception) {}
    }
    });
}

#pragma mark - Native-style camera

typedef NS_ENUM(NSInteger, WNCCameraMode) {
    WNCCameraModeVideo = 0,
    WNCCameraModePhoto = 1,
};

@interface WNCCameraViewController : UIViewController
    <AVCapturePhotoCaptureDelegate, AVCaptureFileOutputRecordingDelegate>
@property (nonatomic, strong) UIViewController *presenter;
@property (nonatomic, strong) UIViewController *interceptedPage;
@end

@interface WNCCameraViewController () <AVCaptureAudioDataOutputSampleBufferDelegate, AVCaptureFileOutputRecordingDelegate>
- (BOOL)deliverViaSightDelegateIsVideo:(BOOL)isVideo
                                 image:(UIImage *)image
                                  data:(NSData *)data
                                   url:(NSURL *)url
                                 thumb:(UIImage *)thumb;
- (UIImage *)videoThumbIfNeeded:(BOOL)isVideo url:(NSURL *)url;
- (void)ensureAudioSessionForCapture;
- (void)ensureAudioTrackAsync;
- (void)ensureAudioTrackLocked;
- (BOOL)hasAudioInputLocked;
- (BOOL)rebuildMovieOutputLocked;
- (void)beginRecordingNow;
- (void)recordAfterRearm;
- (void)showMicPermissionHint;
- (float)measureAudioPeakForURL:(NSURL *)url;
- (UIImage *)thumbnailForVideoURL:(NSURL *)url;
- (NSURL *)ensureMp4WithAudioForURL:(NSURL *)url;
- (BOOL)urlHasAudioTrack:(NSURL *)url;
- (NSString *)audioTrackDescForURL:(NSURL *)url;
- (NSURL *)reencodeMp4WithAudioForURL:(NSURL *)url;
- (NSDictionary *)editVideoAttrForURL:(NSURL *)url thumb:(UIImage *)thumb;
- (id)paramModelForURL:(NSURL *)url;
- (NSURL *)prepareVideoForDelivery:(NSURL *)url;
- (void)sendPreparedVideo:(NSURL *)url thumb:(UIImage *)thumb peak:(float)peak;
- (void)finishSightFlowAfterDelivery;
- (void)afterVideoRecorded:(NSURL *)url;
- (void)showReviewForPreparedVideo:(NSURL *)url thumb:(UIImage *)thumb peak:(float)peak;
- (void)finishVideoToAlbumAndExit:(NSURL *)url;
- (void)showVideoSavedHintOn:(UIViewController *)host;
- (void)retryStartSessionAfterInterruption:(NSInteger)attempt;
- (void)sessionDidStartRunning:(NSNotification *)note;
- (void)teardownCapture;
@end

@implementation WNCCameraViewController {
    AVCaptureSession *_session;
    AVCaptureVideoPreviewLayer *_previewLayer;
    AVCapturePhotoOutput *_photoOutput;
    AVCaptureMovieFileOutput *_movieOutput;
    AVCaptureDeviceInput *_videoInput;
    AVCaptureDevice *_device;
    dispatch_queue_t _sessionQueue;

    WNCCameraMode _mode;
    BOOL _isFront;
    double _displayZoom;          // .5 / 1 / 2 / 3 as shown in the pill
    AVCaptureFlashMode _flashMode;
    BOOL _recording;
    BOOL _discardResult;
    BOOL _capturing;
    NSInteger _captureAttempt;
    NSDate *_recordStart;
    NSTimer *_recordTimer;
    NSURL *_movieURL;
    CGFloat _pinchStartZoom;

    UIView *_bottomBar;
    UIView *_zoomPill;
    NSMutableArray<UIButton *> *_zoomButtons;
    UIButton *_videoModeButton;
    UIButton *_photoModeButton;
    UIButton *_shutterButton;
    UIView *_shutterInner;
    UIButton *_flipButton;
    UIButton *_closeButton;
    UIButton *_flashButton;
    UIButton *_wechatCameraButton;
    UILabel *_timerLabel;
    UILabel *_statusLabel;
    NSInteger _startRetries;
    UIViewController *_cachedChatHost;
    NSArray *_cachedCandidates;
    UIView *_focusBox;

    // 拍完/录完的确认层：左下「取消」，右下「发送」
    UIView *_reviewOverlay;
    UIImageView *_reviewImageView;
    UILabel *_reviewHintLabel;
    UIButton *_reviewCancelButton;
    UIButton *_reviewSendButton;
    UIImage *_pendingImage;
    NSData *_pendingData;
    NSURL *_pendingVideoURL;
    BOOL _reviewing;
    BOOL _tornDown;
    BOOL _albumAlertShown;
    BOOL _videoExitStarted;
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskPortrait;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    _mode = gDefaultVideoMode ? WNCCameraModeVideo : WNCCameraModePhoto;
    _displayZoom = 1.0;
    _flashMode = AVCaptureFlashModeOff;
    _sessionQueue = dispatch_queue_create("com.jiboteng.wechatnativecam.session",
                                         DISPATCH_QUEUE_SERIAL);
    // 从这一刻起进入「我们接管」状态。session 还没建，gActiveSessionRef
    // 留空，等 setupSession 建好再填上。
    gActiveCameraRef = (__bridge void *)self;
    gActiveSessionRef = nil;
    // 抢在建 session 之前把音频会话切成 PlayAndRecord：微信在这之前可能
    // 刚放完一条语音/视频号，category 还是 Playback，那样 addAudioInput
    // 和 movieOutput 的 audio connection 都会失败。
    WNCAudioSessionReady(YES);
    [self buildUI];
    [self requestAccessAndStart];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // 每次回到前台都把音频会话抢回来：这段时间里微信可能播过语音条、
    // 刷过视频号，category 已经被它改成 Playback 了。
    WNCAudioSessionReady(YES);
    if (_session && !_session.isRunning) {
        dispatch_async(_sessionQueue, ^{
            [self stopForeignSessionsLocked];
            [self ensureAudioTrackLocked];
            [self->_session startRunning];
            WNCLogAlways(@"session start on appear, running=%d inputs=%lu outputs=%lu",
                         self->_session.isRunning,
                         (unsigned long)self->_session.inputs.count,
                         (unsigned long)self->_session.outputs.count);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_session.isRunning) self->_statusLabel.hidden = YES;
            });
        });
    }
}

// 彻底交还相机与麦克风：停录制 → 停 session → 摘掉所有输入 → 把音频类别
// 还给「播放」再停用。只 stopRunning 是不够的：输入不断开、类别还停在
// PlayAndRecord，灵动岛绿点会一直亮，微信那边的声音也会被卡住，
// 必须杀掉微信重开才恢复。
- (void)teardownCapture {
    if (gActiveCameraRef == (__bridge void *)self) {
        gActiveCameraRef = NULL;
        gActiveSessionRef = nil;
    }
    _tornDown = YES;   // 收页后别让中断重试/恢复逻辑再把相机抢回来
    WNCLogAlways(@"teardown capture recording=%d running=%d inputs=%lu",
                 (int)_recording, (int)_session.isRunning,
                 (unsigned long)_session.inputs.count);
    if (_recording) {
        @try { [_movieOutput stopRecording]; } @catch (__unused NSException *e) {}
        _recording = NO;
    }
    AVCaptureSession *session = _session;
    dispatch_async(_sessionQueue, ^{
        @try {
            if (session.isRunning) [session stopRunning];
        } @catch (__unused NSException *e) {}
        @try {
            [session beginConfiguration];
            for (AVCaptureInput *input in [session.inputs copy]) {
                [session removeInput:input];
            }
            [session commitConfiguration];
        } @catch (__unused NSException *e) {}
        dispatch_async(dispatch_get_main_queue(), ^{
            AVAudioSession *audio = [AVAudioSession sharedInstance];
            NSError *error = nil;
            [audio setCategory:AVAudioSessionCategoryPlayback error:&error];
            [audio setMode:AVAudioSessionModeDefault error:&error];
            [audio setActive:NO
                 withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                       error:&error];
            WNCLogAlways(@"capture torn down inputs=%lu audioErr=%@",
                         (unsigned long)session.inputs.count, error);
        });
    });
    gForeignSession = nil;
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self teardownCapture];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [self teardownCapture];
}

#pragma mark UI

- (UIButton *)roundButtonWithTitle:(NSString *)title fontSize:(CGFloat)size {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:size weight:UIFontWeightSemibold];
    [button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    button.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
    button.layer.cornerRadius = 22;
    return button;
}

- (void)buildUI {
    // Bottom translucent bar like native Camera.
    _bottomBar = [[UIView alloc] init];
    _bottomBar.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.88];
    [self.view addSubview:_bottomBar];

    // Zoom pill: .5  1x  2  3
    _zoomPill = [[UIView alloc] init];
    _zoomPill.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.72];
    _zoomPill.layer.cornerRadius = 23;
    [self.view addSubview:_zoomPill];
    _zoomButtons = [NSMutableArray array];
    NSArray<NSString *> *labels = @[@".5", @"1×", @"2", @"3"];
    for (NSInteger i = 0; i < (NSInteger)labels.count; i++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        [button setTitle:labels[i] forState:UIControlStateNormal];
        button.tag = i;
        [button addTarget:self action:@selector(zoomButtonTapped:)
         forControlEvents:UIControlEventTouchUpInside];
        [_zoomPill addSubview:button];
        [_zoomButtons addObject:button];
    }

    // Mode strip: 视频 | 照片
    _videoModeButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [_videoModeButton setTitle:@"视频" forState:UIControlStateNormal];
    [_videoModeButton addTarget:self action:@selector(videoModeTapped)
               forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_videoModeButton];

    _photoModeButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [_photoModeButton setTitle:@"照片" forState:UIControlStateNormal];
    [_photoModeButton addTarget:self action:@selector(photoModeTapped)
               forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_photoModeButton];

    // Shutter: white ring, white inner (photo) / red inner (video).
    _shutterButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _shutterButton.backgroundColor = [UIColor clearColor];
    _shutterButton.layer.cornerRadius = 36;
    _shutterButton.layer.borderWidth = 3;
    _shutterButton.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.95].CGColor;
    [_shutterButton addTarget:self action:@selector(shutterTapped)
             forControlEvents:UIControlEventTouchUpInside];
    _shutterInner = [[UIView alloc] init];
    _shutterInner.userInteractionEnabled = NO;
    [_shutterButton addSubview:_shutterInner];
    [self.view addSubview:_shutterButton];

    _closeButton = [self roundButtonWithTitle:@"✕" fontSize:18];
    [_closeButton addTarget:self action:@selector(closeTapped)
           forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_closeButton];

    _flipButton = [self roundButtonWithTitle:@"⟳" fontSize:22];
    [_flipButton addTarget:self action:@selector(flipTapped)
          forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_flipButton];

    _wechatCameraButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [_wechatCameraButton setTitle:@"微信相机" forState:UIControlStateNormal];
    _wechatCameraButton.titleLabel.font =
        [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [_wechatCameraButton setTitleColor:[UIColor whiteColor]
                                forState:UIControlStateNormal];
    _wechatCameraButton.backgroundColor =
        [[UIColor blackColor] colorWithAlphaComponent:0.45];
    _wechatCameraButton.layer.cornerRadius = 15;
    [_wechatCameraButton addTarget:self
                             action:@selector(wechatCameraTapped)
                   forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_wechatCameraButton];

    _flashButton = [self roundButtonWithTitle:@"⚡︎" fontSize:18];
    [_flashButton addTarget:self action:@selector(flashTapped)
           forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_flashButton];

    _timerLabel = [[UILabel alloc] init];
    _timerLabel.textColor = [UIColor whiteColor];
    _timerLabel.font = [UIFont monospacedDigitSystemFontOfSize:16
                                                        weight:UIFontWeightSemibold];
    _timerLabel.textAlignment = NSTextAlignmentCenter;
    _timerLabel.backgroundColor = [[UIColor redColor] colorWithAlphaComponent:0.85];
    _timerLabel.layer.cornerRadius = 12;
    _timerLabel.layer.masksToBounds = YES;
    _timerLabel.hidden = YES;
    [self.view addSubview:_timerLabel];

    _statusLabel = [[UILabel alloc] init];
    _statusLabel.text = @"相机启动中…";
    _statusLabel.textColor = [UIColor whiteColor];
    _statusLabel.font = [UIFont systemFontOfSize:16];
    _statusLabel.textAlignment = NSTextAlignmentCenter;
    _statusLabel.numberOfLines = 0;
    [self.view addSubview:_statusLabel];

    _focusBox = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 72, 72)];
    _focusBox.layer.borderWidth = 1.5;
    _focusBox.layer.borderColor =
        [UIColor colorWithRed:1.0 green:0.8 blue:0.0 alpha:1.0].CGColor;
    _focusBox.hidden = YES;
    _focusBox.userInteractionEnabled = NO;
    [self.view addSubview:_focusBox];

    UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc]
        initWithTarget:self action:@selector(handlePinch:)];
    [self.view addGestureRecognizer:pinch];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleTapFocus:)];
    [self.view addGestureRecognizer:tap];

    UISwipeGestureRecognizer *swipeLeft = [[UISwipeGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleSwipe:)];
    swipeLeft.direction = UISwipeGestureRecognizerDirectionLeft;
    [self.view addGestureRecognizer:swipeLeft];

    UISwipeGestureRecognizer *swipeRight = [[UISwipeGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleSwipe:)];
    swipeRight.direction = UISwipeGestureRecognizerDirectionRight;
    [self.view addGestureRecognizer:swipeRight];

    [self refreshModeUI];
    [self refreshZoomUI];
    [self refreshFlashUI];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect bounds = self.view.bounds;
    CGFloat width = bounds.size.width;
    CGFloat height = bounds.size.height;
    CGFloat bottomInset = self.view.safeAreaInsets.bottom;
    CGFloat topInset = self.view.safeAreaInsets.top;

    _previewLayer.frame = bounds;

    CGFloat barHeight = 168 + bottomInset;
    _bottomBar.frame = CGRectMake(0, height - barHeight, width, barHeight);
    CGFloat barTop = height - barHeight;

    // 变焦胶囊整块放在底栏上方，不再压底栏边线，避免和快门视觉重合。
    CGFloat pillWidth = 214, pillHeight = 46;
    _zoomPill.frame = CGRectMake((width - pillWidth) / 2,
                                 barTop - pillHeight - 12,
                                 pillWidth, pillHeight);
    CGFloat slot = pillWidth / 4.0;
    for (NSInteger i = 0; i < (NSInteger)_zoomButtons.count; i++) {
        UIButton *button = _zoomButtons[i];
        BOOL selected = [self zoomValueForIndex:i] == _displayZoom;
        CGFloat diameter = selected ? 42 : 34;
        button.frame = CGRectMake(slot * i + (slot - diameter) / 2,
                                  (pillHeight - diameter) / 2,
                                  diameter, diameter);
        button.layer.cornerRadius = diameter / 2;
    }

    CGFloat modeY = barTop + 16;
    _videoModeButton.frame = CGRectMake(width / 2 - 104, modeY, 84, 30);
    _photoModeButton.frame = CGRectMake(width / 2 + 20, modeY, 84, 30);

    CGFloat shutterSize = 72;
    CGFloat shutterY = height - bottomInset - 96;
    _shutterButton.frame = CGRectMake((width - shutterSize) / 2,
                                      shutterY, shutterSize, shutterSize);
    [self refreshShutterUI];

    CGFloat sideY = shutterY + (shutterSize - 44) / 2;
    _closeButton.frame = CGRectMake(26, sideY, 44, 44);
    _flipButton.frame = CGRectMake(width - 70, sideY, 44, 44);
    _flashButton.frame = CGRectMake(width - 64, topInset + 12, 44, 44);
    _wechatCameraButton.frame = CGRectMake(16, topInset + 18, 76, 30);
    _timerLabel.frame = CGRectMake((width - 84) / 2, topInset + 14, 84, 26);
    _statusLabel.frame = CGRectMake(24, height / 2 - 40, width - 48, 80);
    [self layoutReviewOverlay];
}

- (double)zoomValueForIndex:(NSInteger)index {
    static const double values[4] = {0.5, 1.0, 2.0, 3.0};
    return values[index];
}

- (void)refreshZoomUI {
    for (NSInteger i = 0; i < (NSInteger)_zoomButtons.count; i++) {
        UIButton *button = _zoomButtons[i];
        BOOL selected = [self zoomValueForIndex:i] == _displayZoom;
        button.backgroundColor = selected
            ? [[UIColor blackColor] colorWithAlphaComponent:0.85]
            : [[UIColor blackColor] colorWithAlphaComponent:0.55];
        [button setTitleColor:(selected
            ? [UIColor colorWithRed:1.0 green:0.8 blue:0.0 alpha:1.0]
            : [UIColor whiteColor]) forState:UIControlStateNormal];
        button.titleLabel.font = [UIFont systemFontOfSize:(selected ? 17 : 14)
                                                   weight:UIFontWeightSemibold];
    }
    _zoomPill.hidden = _isFront;
    [self.view setNeedsLayout];
}

- (void)refreshModeUI {
    UIColor *yellow = [UIColor colorWithRed:1.0 green:0.8 blue:0.0 alpha:1.0];
    BOOL video = (_mode == WNCCameraModeVideo);
    [_videoModeButton setTitleColor:(video ? yellow : [UIColor whiteColor])
                           forState:UIControlStateNormal];
    [_photoModeButton setTitleColor:(video ? [UIColor whiteColor] : yellow)
                            forState:UIControlStateNormal];
    _videoModeButton.titleLabel.font =
        [UIFont systemFontOfSize:17 weight:(video ? UIFontWeightBold
                                                  : UIFontWeightRegular)];
    _photoModeButton.titleLabel.font =
        [UIFont systemFontOfSize:17 weight:(video ? UIFontWeightRegular
                                                  : UIFontWeightBold)];
    [self refreshShutterUI];
    [self.view setNeedsLayout];
}

- (void)refreshShutterUI {
    BOOL video = (_mode == WNCCameraModeVideo);
    CGFloat inset = _recording ? 17.0 : (video ? 8.0 : 7.0);
    _shutterInner.frame = CGRectInset(_shutterButton.bounds, inset, inset);
    _shutterInner.backgroundColor = video
        ? [UIColor colorWithRed:1.0 green:0.24 blue:0.18 alpha:1.0]
        : [UIColor whiteColor];
    _shutterInner.layer.cornerRadius = _recording
        ? 8.0
        : _shutterInner.bounds.size.width / 2.0;
}

- (void)refreshFlashUI {
    NSString *title = @"⚡︎";
    UIColor *color = [UIColor whiteColor];
    if (_flashMode == AVCaptureFlashModeOn) {
        color = [UIColor colorWithRed:1.0 green:0.8 blue:0.0 alpha:1.0];
    } else if (_flashMode == AVCaptureFlashModeAuto) {
        title = @"⚡︎A";
        color = [UIColor colorWithRed:1.0 green:0.8 blue:0.0 alpha:1.0];
    }
    [_flashButton setTitle:title forState:UIControlStateNormal];
    [_flashButton setTitleColor:color forState:UIControlStateNormal];
}

#pragma mark Session setup

- (void)requestAccessAndStart {
    AVAuthorizationStatus status =
        [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (status == AVAuthorizationStatusAuthorized) {
        [self setupSession];
    } else if (status == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo
                                 completionHandler:^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (granted) [self setupSession];
                else [self showPermissionAlert];
            });
        }];
    } else {
        [self showPermissionAlert];
    }
    // Microphone for video: 必须在开始建 session 之前就确认，并且回调里
    // 要真的去补 input。原来这里是个空 block，用户点「允许」之后没有任何
    // 代码回头把麦克风挂进 session —— 本次进相机就永远是哑的。
    AVAuthorizationStatus micStatus =
        [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (micStatus == AVAuthorizationStatusNotDetermined) {
        __weak typeof(self) weakSelf = self;
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio
                                 completionHandler:^(BOOL granted) {
            WNCLogAlways(@"mic permission granted=%d", granted);
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) self2 = weakSelf;
                if (!self2) return;
                if (granted) [self2 ensureAudioTrackAsync];
                else [self2 showMicPermissionHint];
            });
        }];
    } else if (micStatus != AVAuthorizationStatusAuthorized) {
        // 已经明确拒过：这次进来先把话说明白，别让用户录完才发现没声。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self showMicPermissionHint];
        });
    }
}

// 音量键/耳机等场景下 category 会被别人改走，进页面再抢一次。
- (void)ensureAudioSessionForCapture {
    WNCAudioSessionReady(YES);
}

- (void)showMicPermissionHint {
    if (gMicHintShown) return;
    gMicHintShown = YES;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"麦克风没有权限"
        message:@"现在录视频会没有声音。去 设置 → 微信 → 麦克风 打开，再回来录。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
                                              style:UIAlertActionStyleDefault
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// 授权刚拿到（或从设置回来）：补 audio input，并把 movieOutput 摘掉重挂，
// 让 AVFoundation 重新按「当前已有 input」计算 connections。
// 这一步不能省：connections 是 addOutput 那一刻定下来的，后加的 input
// 不会自动生成对应的 audio connection。
- (void)ensureAudioTrackAsync {
    dispatch_async(_sessionQueue, ^{
        [self ensureAudioTrackLocked];
    });
}

- (void)ensureAudioTrackLocked {
    if (!_session) return;
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]
        != AVAuthorizationStatusAuthorized) {
        return;
    }
    BOOL hadAudioInput = NO;
    for (AVCaptureDeviceInput *input in _session.inputs) {
        if ([input.device hasMediaType:AVMediaTypeAudio]) {
            hadAudioInput = YES;
            break;
        }
    }
    BOOL hasAudioConn =
        ([_movieOutput connectionWithMediaType:AVMediaTypeAudio] != nil);
    if (hadAudioInput && hasAudioConn) return;

    // 现在必须已经处于 PlayAndRecord，否则 addInput 也可能白搭。
    WNCAudioSessionReady(YES);

    [_session beginConfiguration];
    if (!hadAudioInput) {
        AVCaptureDevice *mic =
            [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio];
        if (mic) {
            NSError *error = nil;
            AVCaptureDeviceInput *audioInput =
                [AVCaptureDeviceInput deviceInputWithDevice:mic error:&error];
            if (audioInput) {
                if ([_session canAddInput:audioInput]) {
                    [_session addInput:audioInput];
                    hadAudioInput = YES;
                } else {
                    WNCLogAlways(@"cannot add mic input, preset=%@ err=%@",
                                 _session.sessionPreset, error);
                }
            }
        }
    }
    // 关键：摘掉重挂 movieOutput，逼 AVFoundation 重算 connections。
    // 照片 preset 下挂不上录像输出，所以只在视频模式做这一步。
    if (_movieOutput && _mode == WNCCameraModeVideo) {
        if ([_session.outputs containsObject:_movieOutput]) {
            [_session removeOutput:_movieOutput];
        }
        if ([_session canAddOutput:_movieOutput]) {
            [_session addOutput:_movieOutput];
        }
        AVCaptureConnection *videoConn =
            [_movieOutput connectionWithMediaType:AVMediaTypeVideo];
        if (videoConn.isVideoOrientationSupported) {
            videoConn.videoOrientation = AVCaptureVideoOrientationPortrait;
        }
        if (videoConn.isVideoStabilizationSupported) {
            videoConn.preferredVideoStabilizationMode =
                AVCaptureVideoStabilizationModeCinematic;
        }
        AVCaptureConnection *audioConn =
            [_movieOutput connectionWithMediaType:AVMediaTypeAudio];
        if (audioConn) {
            audioConn.enabled = YES;
        }
    }
    [_session commitConfiguration];
    WNCLogAlways(@"ensureAudioTrack hadInput=%d inputNow=%d audioConn=%d",
                 (int)hadAudioInput,
                 (int)([self hasAudioInputLocked]),
                 (int)([_movieOutput connectionWithMediaType:
                        AVMediaTypeAudio] != nil));
}

- (BOOL)hasAudioInputLocked {
    for (AVCaptureDeviceInput *input in _session.inputs) {
        if ([input.device hasMediaType:AVMediaTypeAudio]) return YES;
    }
    return NO;
}

- (void)showPermissionAlert {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"没有相机权限"
        message:@"去 设置 → 微信 → 相机 打开权限，再回来拍。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *a) {
        [self dismissViewControllerAnimated:YES completion:nil];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (AVCaptureDevice *)deviceWithType:(AVCaptureDeviceType)type
                           position:(AVCaptureDevicePosition)position {
    AVCaptureDeviceDiscoverySession *discovery =
        [AVCaptureDeviceDiscoverySession
            discoverySessionWithDeviceTypes:@[type]
                                  mediaType:AVMediaTypeVideo
                                   position:position];
    return discovery.devices.firstObject;
}

- (void)setupSession {
    _session = [[AVCaptureSession alloc] init];
    if (gActiveCameraRef == (__bridge void *)self) {
        gActiveSessionRef = _session;   // 只有这台是我们自己的，别的都不许起
    }
    // 千万不要把 automaticallyConfiguresApplicationAudioSession 设成 NO：
    // 一旦 audio 输入存在，AVFoundation 就不再替我们激活音频会话，
    // startRunning 会直接抛 -11800（界面上就是「相机启动失败，正在重试…
    // 这项操作无法完成」）。保持默认 YES，音频会话的类别在录制前另行设置。
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(sessionRuntimeError:)
                   name:AVCaptureSessionRuntimeErrorNotification
                 object:_session];
    [center addObserver:self selector:@selector(sessionInterrupted:)
                   name:AVCaptureSessionWasInterruptedNotification
                 object:_session];
    [center addObserver:self selector:@selector(sessionInterruptionEnded:)
                   name:AVCaptureSessionInterruptionEndedNotification
                 object:_session];
    // 只要 session 真的跑起来就把「相机被占用/被收走」的提示收掉。
    // 之前提示只在重试那一刻判一次，系统后来自己恢复时提示会一直挂着（截图就是这样）。
    [center addObserver:self selector:@selector(sessionDidStartRunning:)
                   name:AVCaptureSessionDidStartRunningNotification
                 object:_session];
    // 静音的真凶监听：微信放语音条、接电话、切后台，都会让我们的音频会话
    // 被系统强制置为 inactive。这时 session 还在跑、audioConn 还是 1，
    // 但麦克风不再出样本帧 —— 录出来的就是「有声轨、全零」的那个文件。
    // 抓住所有可能让音频会话失活的通知，立刻重激活。
    [center addObserver:self selector:@selector(audioSessionGotInterrupted:)
                   name:AVAudioSessionInterruptionNotification
                 object:nil];
    [center addObserver:self selector:@selector(audioSessionRouteChanged:)
                   name:AVAudioSessionRouteChangeNotification
                 object:nil];
    [center addObserver:self selector:@selector(audioSessionMediaServicesReset:)
                   name:AVAudioSessionMediaServicesWereResetNotification
                 object:nil];
    [center addObserver:self selector:@selector(audioSessionSilenceHint:)
                   name:AVAudioSessionSilenceSecondaryAudioHintNotification
                 object:nil];
    [center addObserver:self selector:@selector(appDidBecomeActive:)
                   name:UIApplicationDidBecomeActiveNotification
                 object:nil];
    _previewLayer = [AVCaptureVideoPreviewLayer layerWithSession:_session];
    _previewLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    _previewLayer.frame = self.view.bounds;
    [self.view.layer insertSublayer:_previewLayer atIndex:0];
    if (_previewLayer.connection.isVideoOrientationSupported) {
        _previewLayer.connection.videoOrientation =
            AVCaptureVideoOrientationPortrait;
    }

    dispatch_async(_sessionQueue, ^{
        [self stopForeignSessionsLocked];
        [self configureSessionLocked];
        [self->_session startRunning];
        WNCLogAlways(@"session started running=%d preset=%@ inputs=%lu outputs=%lu device=%@",
                     self->_session.isRunning, self->_session.sessionPreset,
                     (unsigned long)self->_session.inputs.count,
                     (unsigned long)self->_session.outputs.count,
                     self->_device.localizedName);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_session.isRunning) self->_statusLabel.hidden = YES;
            else self->_statusLabel.text = @"相机没启动起来，把这屏截图发我";
        });
    });
}

// WeChat's own camera page may already have started its capture
// session before we intercepted it; two sessions on one camera means
// our preview stays black. Find and stop any foreign session hanging
// off the intercepted page (preview layers + ivars).
- (void)stopForeignSessionsLocked {
    if (gForeignSession && gForeignSession != self->_session) {
        if (gForeignSession.isRunning) {
            WNCLogAlways(@"stopping cached WeChat camera session");
            @try { [gForeignSession stopRunning]; } @catch (__unused NSException *e) {}
        }
        // 一次只认当前这一页的 session：微信随后可能把这台 session 拿去做
        // 相册视频预览，我们再拿旧指针去 stopRunning 就会把它打崩。
        gForeignSession = nil;
        return;
    }
    NSMutableSet *sessions = [NSMutableSet set];
    NSMutableArray<CALayer *> *stack = [NSMutableArray array];
    if (self.interceptedPage.view.layer) {
        [stack addObject:self.interceptedPage.view.layer];
    }
    while (stack.count > 0) {
        CALayer *layer = stack.lastObject;
        [stack removeLastObject];
        if ([layer isKindOfClass:[AVCaptureVideoPreviewLayer class]]) {
            AVCaptureSession *foreign =
                [(AVCaptureVideoPreviewLayer *)layer session];
            if (foreign && foreign != self->_session) {
                [sessions addObject:foreign];
            }
        }
        for (CALayer *sub in layer.sublayers) [stack addObject:sub];
    }
    Class pageClass = [self.interceptedPage class];
    while (pageClass && pageClass != [UIViewController class] &&
           pageClass != [NSObject class]) {
        unsigned int ivarCount = 0;
        Ivar *ivars = class_copyIvarList(pageClass, &ivarCount);
        for (unsigned int i = 0; i < ivarCount; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!type || type[0] != '@') continue;
            @try {
                id value = object_getIvar(self.interceptedPage, ivars[i]);
                if ([value isKindOfClass:[AVCaptureSession class]] &&
                    value != _session) {
                    [sessions addObject:value];
                }
            } @catch (__unused NSException *exception) {}
        }
        if (ivars) free(ivars);
        pageClass = class_getSuperclass(pageClass);
    }
    if (!gStoppedForeignSessions) gStoppedForeignSessions = [NSMutableArray array];
    for (AVCaptureSession *foreign in sessions) {
        if (foreign.isRunning) {
            WNCLogAlways(@"stopping WeChat's own camera session %@", foreign);
            @try { [foreign stopRunning]; } @catch (__unused NSException *e) {}
            if (![gStoppedForeignSessions containsObject:foreign]) {
                [gStoppedForeignSessions addObject:foreign];
            }
        }
    }
}

- (void)sessionRuntimeError:(NSNotification *)note {
    NSError *error = note.userInfo[AVCaptureSessionErrorKey];
    WNCLogAlways(@"session runtime error %@", error);
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_statusLabel.hidden = NO;
        self->_statusLabel.text =
            [NSString stringWithFormat:@"相机启动失败，正在重试…\n%@", error.localizedDescription ?: @""];
    });
    if (_startRetries < 5) {
        _startRetries++;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.6 * NSEC_PER_SEC)),
                       _sessionQueue, ^{
            [self stopForeignSessionsLocked];
            if (!self->_session.isRunning) [self->_session startRunning];
            WNCLogAlways(@"session retry %ld running=%d",
                         (long)self->_startRetries, self->_session.isRunning);
            if (self->_session.isRunning) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    self->_statusLabel.hidden = YES;
                });
            }
        });
    }
}

- (void)sessionInterrupted:(NSNotification *)note {
    NSInteger reason = [note.userInfo[AVCaptureSessionInterruptionReasonKey]
                        integerValue];
    WNCLogAlways(@"session interrupted reason=%ld info=%@", (long)reason,
                 note.userInfo);
    BOOL audioBusy = (reason ==
        AVCaptureSessionInterruptionReasonAudioDeviceInUseByAnotherClient);
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_statusLabel.hidden = NO;
        if (audioBusy) {
            self->_statusLabel.text = @"麦克风被别的功能占用，正在等待…";
        } else if (reason == 3) {
            self->_statusLabel.text = @"相机被系统收走了（有别的 App 在前台），回来就恢复";
        } else {
            self->_statusLabel.text = @"相机被占用，正在重试…";
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.6 * NSEC_PER_SEC)),
                   _sessionQueue, ^{
        [self stopForeignSessionsLocked];
        // 麦克风被抢走时音频会话一定被改过，必须重设 category 再起 session，
        // 否则 session 起来了但 audio connection 还是断的。
        if (self->_tornDown) return;
        WNCAudioSessionReady(YES);
        // reason=3（多窗口/后台抢占）同样会把音频连接打断，这里一并重建。
        // 之前只在 audioBusy 时重建，结果从后台回来那些录像 peak 往往是 0。
        [self ensureAudioTrackLocked];
        if (!self->_session.isRunning) [self->_session startRunning];
        if (self->_session.isRunning) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_statusLabel.hidden = YES;
            });
        } else {
            [self retryStartSessionAfterInterruption:1];
        }
        WNCLogAlways(@"after interruption resume reason=%ld running=%d audioIn=%d audioConn=%d",
                     (long)reason,
                     self->_session.isRunning,
                     (int)[self hasAudioInputLocked],
                     (int)([self->_movieOutput connectionWithMediaType:
                            AVMediaTypeAudio] != nil));
    });
}

- (void)sessionDidStartRunning:(NSNotification *)note {
    _startRetries = 0;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_statusLabel.hidden = YES;
    });
}

// 中断后反复尝试把 session 拉起来，最多 6 次，每次 0.8 秒。
- (void)retryStartSessionAfterInterruption:(NSInteger)attempt {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.8 * NSEC_PER_SEC)),
                   _sessionQueue, ^{
        if (self->_tornDown) return;
        [self stopForeignSessionsLocked];
        WNCAudioSessionReady(YES);
        [self ensureAudioTrackLocked];
        if (!self->_session.isRunning) [self->_session startRunning];
        BOOL running = self->_session.isRunning;
        WNCLogAlways(@"interruption retry %ld running=%d", (long)attempt, (int)running);
        if (running) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_statusLabel.hidden = YES;
            });
            return;
        }
        if (attempt < 4) {
            [self retryStartSessionAfterInterruption:attempt + 1];
        } else {
            // 试了四轮还拿不回来：相机是被别的客户端占着（多半是微信自己的
            // 取景页又起了一台 session）。继续耗着只会一直亮绿点，干脆收掉
            // 我们的相机回聊天，把硬件让出去。
            dispatch_async(dispatch_get_main_queue(), ^{
                [self giveUpOnCamera];
            });
        }
    });
}

// 相机彻底拿不回来：交还硬件、提示一句、回聊天。
- (void)giveUpOnCamera {
    WNCLogAlways(@"giving up on camera, session running=%d", (int)_session.isRunning);
    [self teardownCapture];
    _statusLabel.hidden = NO;
    _statusLabel.text = @"相机被别的 App 占用了，先回聊天";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self leaveCameraToChat];
    });
}

- (void)sessionInterruptionEnded:(NSNotification *)note {
    WNCLogAlways(@"session interruption ended");
    dispatch_async(_sessionQueue, ^{
        WNCAudioSessionReady(YES);
        [self ensureAudioTrackLocked];
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_statusLabel.hidden = YES;
    });
}

#pragma mark 音频会话失活监听（静音的真正来源）

// 微信放语音条 / 来电话 / 切后台，音频会话会被系统强制 inactive。
// session 照样在跑，audioConn 照样是 1，麦克风却不再出样本帧。
// 每次失活都立刻抢回来，这是「音轨在但内容全零」的唯一解法。
- (void)audioSessionGotInterrupted:(NSNotification *)note {
    if (_tornDown) return;
    NSInteger type = [note.userInfo[AVAudioSessionInterruptionTypeKey]
                      integerValue];
    WNCLogAlways(@"🔇 AVAudioSession interrupted type=%ld recording=%d",
                 (long)type, (int)_recording);
    if (type == AVAudioSessionInterruptionTypeEnded) {
        WNCAudioSessionReady(YES);
        dispatch_async(_sessionQueue, ^{
            [self ensureAudioTrackLocked];
            if (!self->_session.isRunning) [self->_session startRunning];
        });
    } else if (_recording) {
        // 录音过程中被打断，会话已经断了，立刻重设，别等录完才发现全零。
        WNCAudioSessionReady(YES);
        dispatch_async(_sessionQueue, ^{
            [self ensureAudioTrackLocked];
        });
    }
}

- (void)audioSessionRouteChanged:(NSNotification *)note {
    if (_tornDown) return;
    NSInteger reason = [note.userInfo[AVAudioSessionRouteChangeReasonKey]
                        integerValue];
    // 插拔耳机、蓝牙切换都会换一次 route，route 一变音频连接就作废。
    // 录制中尤其要重建，否则后半段全静音。
    WNCLogAlways(@"🔈 audio route changed reason=%ld recording=%d",
                 (long)reason, (int)_recording);
    if (_recording || reason == AVAudioSessionRouteChangeReasonNewDeviceAvailable ||
        reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable) {
        WNCAudioSessionReady(YES);
        dispatch_async(_sessionQueue, ^{
            [self ensureAudioTrackLocked];
        });
    }
}

- (void)audioSessionMediaServicesReset:(NSNotification *)note {
    // 音频服务被系统重启（打电话、control center 之类的后遗症），
    // 这时所有 capture 连接全部失效，必须整台 session 重来。
    WNCLogAlways(@"🔁 audio media services were reset, rebuilding session");
    dispatch_async(_sessionQueue, ^{
        WNCAudioSessionReady(YES);
        if (self->_session.isRunning) [self->_session stopRunning];
        [self ensureAudioTrackLocked];
        [self->_session startRunning];
    });
}

- (void)audioSessionSilenceHint:(NSNotification *)note {
    NSInteger type = [note.userInfo[AVAudioSessionSilenceSecondaryAudioHintTypeKey]
                      integerValue];
    WNCLogAlways(@"🔉 silence hint type=%ld", (long)type);
}

- (void)appDidBecomeActive:(NSNotification *)note {
    // 从后台回来：会话必然被系统收走过，无条件重设 + 重建音轨。
    WNCLogAlways(@"📱 app became active, reasserting audio");
    WNCAudioSessionReady(YES);
    if (_session) {
        dispatch_async(_sessionQueue, ^{
            [self ensureAudioTrackLocked];
            if (!self->_session.isRunning) [self->_session startRunning];
        });
    }
}

// Runs on _sessionQueue.
- (void)configureSessionLocked {
    [_session beginConfiguration];
    _session.sessionPreset = (_mode == WNCCameraModePhoto)
        ? AVCaptureSessionPresetPhoto
        : [self videoPresetLocked];

    _device = [self deviceWithType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                          position:AVCaptureDevicePositionBack];
    if (_device) {
        NSError *error = nil;
        _videoInput = [AVCaptureDeviceInput deviceInputWithDevice:_device
                                                             error:&error];
        if (_videoInput && [_session canAddInput:_videoInput]) {
            [_session addInput:_videoInput];
        }
    }

    // 麦克风只在「能录像的 preset」下挂。AVCaptureSessionPresetPhoto 是纯静态
    // 拍照档，这个档位下加麦克风 canAddInput 直接返回 NO，硬加会让整次
    // commitConfiguration 把 session 打回未配置状态。照片模式本来也不录音，
    // 等切到视频模式时 setMode: 会按正确顺序补上。
    if (_mode == WNCCameraModeVideo) {
        [self addAudioInputLocked];
    }
    WNCLogAlways(@"configure micStatus=%ld inputs=%lu preset=%@",
                 (long)[AVCaptureDevice authorizationStatusForMediaType:
                        AVMediaTypeAudio],
                 (unsigned long)_session.inputs.count,
                 _session.sessionPreset);

    _photoOutput = [[AVCapturePhotoOutput alloc] init];
    if ([_session canAddOutput:_photoOutput]) {
        [_session addOutput:_photoOutput];
    }

    _movieOutput = [[AVCaptureMovieFileOutput alloc] init];
    // 顺序是硬要求：audio input 必须先到位，再 addOutput，AVFoundation 才会
    // 在那一刻按已有 input 生成 audio connection。反过来就永远只有视频轨。
    // Photo preset 下 canAddOutput 本来就会拒，所以照片模式不必挂它。
    if (_mode == WNCCameraModeVideo) {
        [self rebuildMovieOutputLocked];
    }

    [_session commitConfiguration];
    NSUInteger audioInputs = 0;
    for (AVCaptureDeviceInput *input in _session.inputs) {
        if ([input.device hasMediaType:AVMediaTypeAudio]) audioInputs++;
    }
    WNCLogAlways(@"session ready device=%@ inputs=%lu audioInputs=%lu audioConn=%d",
                 _device.localizedName,
                 (unsigned long)_session.inputs.count,
                 (unsigned long)audioInputs,
                 (int)([_movieOutput connectionWithMediaType:
                        AVMediaTypeAudio] != nil));
}

// 把 movieOutput 摘掉再挂回去，逼 AVFoundation 按「当前已有 input」重新
// 计算 connections。任何一次补麦克风之后都必须调用，否则音频连接不会出现。
- (BOOL)rebuildMovieOutputLocked {
    if (!_movieOutput) return NO;
    if ([_session.outputs containsObject:_movieOutput]) {
        [_session removeOutput:_movieOutput];
    }
    if (![_session canAddOutput:_movieOutput]) {
        return NO;
    }
    [_session addOutput:_movieOutput];
    AVCaptureConnection *videoConn =
        [_movieOutput connectionWithMediaType:AVMediaTypeVideo];
    if (videoConn.isVideoOrientationSupported) {
        videoConn.videoOrientation = AVCaptureVideoOrientationPortrait;
    }
    if (videoConn.isVideoStabilizationSupported) {
        videoConn.preferredVideoStabilizationMode =
            AVCaptureVideoStabilizationModeCinematic;
    }
    AVCaptureConnection *audioConn =
        [_movieOutput connectionWithMediaType:AVMediaTypeAudio];
    if (audioConn) audioConn.enabled = YES;
    return YES;
}

- (void)addAudioInputLocked {
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]
        != AVAuthorizationStatusAuthorized) {
        WNCLogAlways(@"addAudioInput skipped: not authorized (%ld)",
                     (long)[AVCaptureDevice authorizationStatusForMediaType:
                            AVMediaTypeAudio]);
        return;
    }
    for (AVCaptureDeviceInput *input in _session.inputs) {
        if ([input.device hasMediaType:AVMediaTypeAudio]) {
            return;
        }
    }
    AVCaptureDevice *mic =
        [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio];
    if (!mic) {
        WNCLogAlways(@"addAudioInput skipped: no mic device");
        return;
    }
    NSError *error = nil;
    AVCaptureDeviceInput *audioInput =
        [AVCaptureDeviceInput deviceInputWithDevice:mic error:&error];
    if (!audioInput) {
        WNCLogAlways(@"addAudioInput: deviceInput failed %@", error);
        return;
    }
    if ([_session canAddInput:audioInput]) {
        [_session addInput:audioInput];
        WNCLogAlways(@"addAudioInput ok preset=%@ mic=%@",
                     _session.sessionPreset, mic.localizedName);
    } else {
        // Photo preset 下必然走到这里，不是错误，只是这个档位不录像。
        WNCLogAlways(@"addAudioInput rejected preset=%@", _session.sessionPreset);
    }
}

- (NSString *)videoPresetLocked {
    if (gVideo4K &&
        [_session canSetSessionPreset:AVCaptureSessionPreset3840x2160]) {
        return AVCaptureSessionPreset3840x2160;
    }
    return AVCaptureSessionPresetHigh;
}

- (void)applyMaxPhotoDimensionsLocked {
    if (!_device || !_photoOutput) return;
    if (WNCiOS16OrLater()) {
        CMVideoDimensions largest = {0, 0};
        for (NSValue *value in
             _device.activeFormat.supportedMaxPhotoDimensions) {
            CMVideoDimensions dims = value.CMVideoDimensionsValue;
            if ((int64_t)dims.width * dims.height >
                (int64_t)largest.width * largest.height) {
                largest = dims;
            }
        }
        if (largest.width > 0) {
            _photoOutput.maxPhotoDimensions = largest;
        }
    } else {
        _photoOutput.highResolutionCaptureEnabled = YES;
    }
}

#pragma mark Lens / zoom

- (void)zoomButtonTapped:(UIButton *)sender {
    [self applyDisplayZoom:[self zoomValueForIndex:sender.tag]];
}

- (void)applyDisplayZoom:(double)displayZoom {
    _displayZoom = displayZoom;
    [self refreshZoomUI];
    dispatch_async(_sessionQueue, ^{
        [self applyDisplayZoomLocked:displayZoom];
    });
}

// Runs on _sessionQueue. Picks the real lens like native Camera:
// .5 ultra-wide, 1x wide, 2x wide cropped 2x, 3x telephoto.
- (void)applyDisplayZoomLocked:(double)displayZoom {
    AVCaptureDevicePosition position = _isFront
        ? AVCaptureDevicePositionFront : AVCaptureDevicePositionBack;
    AVCaptureDeviceType type = AVCaptureDeviceTypeBuiltInWideAngleCamera;
    CGFloat factor = 1.0;
    if (!_isFront && displayZoom < 1.0) {
        type = AVCaptureDeviceTypeBuiltInUltraWideCamera;
    } else if (!_isFront && displayZoom >= 3.0) {
        AVCaptureDevice *tele = [self deviceWithType:
            AVCaptureDeviceTypeBuiltInTelephotoCamera position:position];
        if (tele) {
            type = AVCaptureDeviceTypeBuiltInTelephotoCamera;
        } else {
            factor = 3.0;
        }
    } else if (displayZoom > 1.0) {
        factor = (CGFloat)displayZoom;
    }

    AVCaptureDevice *target = [self deviceWithType:type position:position];
    if (!target) {  // lens missing (older phone): digital zoom on wide
        target = [self deviceWithType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                             position:position];
        factor = displayZoom < 1.0 ? 1.0 : (CGFloat)displayZoom;
    }
    if (!target) return;

    if (target != _device) {
        [_session beginConfiguration];
        if (_videoInput) [_session removeInput:_videoInput];
        NSError *error = nil;
        AVCaptureDeviceInput *input =
            [AVCaptureDeviceInput deviceInputWithDevice:target error:&error];
        if (input && [_session canAddInput:input]) {
            [_session addInput:input];
            _videoInput = input;
            _device = target;
        } else if (_videoInput && [_session canAddInput:_videoInput]) {
            [_session addInput:_videoInput];  // put the old one back
        }
        [self applyMaxPhotoDimensionsLocked];
        [_session commitConfiguration];
    }

    NSError *error = nil;
    if ([_device lockForConfiguration:&error]) {
        CGFloat maxFactor = MIN(_device.activeFormat.videoMaxZoomFactor, 10.0);
        _device.videoZoomFactor = MIN(MAX(factor, 1.0), maxFactor);
        [_device unlockForConfiguration];
    }
    WNCLog(@"lens=%@ zoom=%.2f", _device.localizedName, _device.videoZoomFactor);
}

- (void)handlePinch:(UIPinchGestureRecognizer *)pinch {
    if (!_device) return;
    if (pinch.state == UIGestureRecognizerStateBegan) {
        _pinchStartZoom = _device.videoZoomFactor;
    } else if (pinch.state == UIGestureRecognizerStateChanged) {
        CGFloat target = _pinchStartZoom * pinch.scale;
        dispatch_async(_sessionQueue, ^{
            NSError *error = nil;
            if ([self->_device lockForConfiguration:&error]) {
                CGFloat maxFactor =
                    MIN(self->_device.activeFormat.videoMaxZoomFactor, 10.0);
                self->_device.videoZoomFactor =
                    MIN(MAX(target, 1.0), maxFactor);
                [self->_device unlockForConfiguration];
            }
        });
    }
}

- (void)handleTapFocus:(UITapGestureRecognizer *)tap {
    CGPoint point = [tap locationInView:self.view];
    // Ignore taps on the controls.
    if (CGRectContainsPoint(_bottomBar.frame, point) ||
        CGRectContainsPoint(_zoomPill.frame, point) ||
        CGRectContainsPoint(_flashButton.frame, point)) {
        return;
    }
    _focusBox.center = point;
    _focusBox.hidden = NO;
    _focusBox.transform = CGAffineTransformMakeScale(1.4, 1.4);
    [UIView animateWithDuration:0.25 animations:^{
        self->_focusBox.transform = CGAffineTransformIdentity;
    } completion:^(__unused BOOL finished) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            self->_focusBox.hidden = YES;
        });
    }];

    CGPoint devicePoint =
        [_previewLayer captureDevicePointOfInterestForPoint:point];
    dispatch_async(_sessionQueue, ^{
        NSError *error = nil;
        if ([self->_device lockForConfiguration:&error]) {
            if ([self->_device isFocusPointOfInterestSupported] &&
                [self->_device isFocusModeSupported:
                    AVCaptureFocusModeAutoFocus]) {
                self->_device.focusPointOfInterest = devicePoint;
                self->_device.focusMode = AVCaptureFocusModeAutoFocus;
            }
            if ([self->_device isExposurePointOfInterestSupported] &&
                [self->_device isExposureModeSupported:
                    AVCaptureExposureModeAutoExpose]) {
                self->_device.exposurePointOfInterest = devicePoint;
                self->_device.exposureMode = AVCaptureExposureModeAutoExpose;
            }
            [self->_device unlockForConfiguration];
        }
    });
}

#pragma mark Mode / controls

- (void)setMode:(WNCCameraMode)mode {
    if (_mode == mode || _recording) return;
    _mode = mode;
    [self refreshModeUI];
    dispatch_async(_sessionQueue, ^{
        // 切到视频模式前先抢音频会话，别等 startRecording 才抢；
        // 这时微信可能刚播完一条语音，category 还是 Playback。
        if (mode == WNCCameraModeVideo) WNCAudioSessionReady(YES);
        [self->_session beginConfiguration];
        self->_session.sessionPreset = (mode == WNCCameraModePhoto)
            ? AVCaptureSessionPresetPhoto
            : [self videoPresetLocked];
        if (mode == WNCCameraModeVideo) {
            // 顺序不能变：preset → audio input → 重挂 movieOutput。
            [self addAudioInputLocked];
            [self rebuildMovieOutputLocked];
        } else if ([self->_session.outputs containsObject:self->_movieOutput]) {
            [self->_session removeOutput:self->_movieOutput];
        }
        [self applyMaxPhotoDimensionsLocked];
        [self->_session commitConfiguration];
        if (!self->_session.isRunning) [self->_session startRunning];
        WNCLogAlways(@"mode=%ld preset=%@ running=%d audioIn=%d audioConn=%d",
                     (long)mode, self->_session.sessionPreset,
                     self->_session.isRunning,
                     (int)[self hasAudioInputLocked],
                     (int)([self->_movieOutput connectionWithMediaType:
                            AVMediaTypeAudio] != nil));
    });
}

- (void)videoModeTapped { [self setMode:WNCCameraModeVideo]; }
- (void)photoModeTapped { [self setMode:WNCCameraModePhoto]; }

- (void)handleSwipe:(UISwipeGestureRecognizer *)swipe {
    if (swipe.direction == UISwipeGestureRecognizerDirectionLeft) {
        [self setMode:WNCCameraModePhoto];
    } else {
        [self setMode:WNCCameraModeVideo];
    }
}

- (void)flipTapped {
    if (_recording) return;
    _isFront = !_isFront;
    if (_isFront) _displayZoom = 1.0;
    [self refreshZoomUI];
    dispatch_async(_sessionQueue, ^{
        [self applyDisplayZoomLocked:self->_displayZoom];
    });
}

- (void)flashTapped {
    if (_flashMode == AVCaptureFlashModeOff) {
        _flashMode = AVCaptureFlashModeOn;
    } else if (_flashMode == AVCaptureFlashModeOn) {
        _flashMode = AVCaptureFlashModeAuto;
    } else {
        _flashMode = AVCaptureFlashModeOff;
    }
    [self refreshFlashUI];
    // In video mode the flash button drives the torch.
    dispatch_async(_sessionQueue, ^{
        if (self->_mode == WNCCameraModeVideo &&
            [self->_device hasTorch]) {
            NSError *error = nil;
            if ([self->_device lockForConfiguration:&error]) {
                self->_device.torchMode =
                    (self->_flashMode == AVCaptureFlashModeOn)
                        ? AVCaptureTorchModeOn : AVCaptureTorchModeOff;
                [self->_device unlockForConfiguration];
            }
        }
    });
}

- (void)closeTapped {
    // Closing means cancel: discard whatever is in flight, do not send.
    _discardResult = YES;
    if (_recording) {
        [_movieOutput stopRecording];
        return;
    }
    BOOL animated = self.interceptedPage.presentingViewController == nil;
    [self dismissViewControllerAnimated:animated completion:^{
        [self dismissInterceptedPageWithCompletion:nil];
    }];
}

- (void)shutterTapped {
    if (_capturing) return;
    if (_mode == WNCCameraModePhoto) {
        [self capturePhoto];
    } else if (_recording) {
        [_movieOutput stopRecording];
    } else {
        [self startRecording];
    }
}

#pragma mark Photo capture

- (void)capturePhoto {
    if (!_session.isRunning || !_device || !_photoOutput) return;
    _capturing = YES;
    _captureAttempt = 0;
    [self capturePhotoAttempt];
}

// Attempt 0: full quality (HEIF, max dimensions, quality priority).
// Attempt 1: plain JPEG, no max dimensions. Attempt 2: bare defaults.
// A settings/format mismatch makes AVFoundation fail the capture
// outright, so degrade instead of showing an error.
- (void)capturePhotoAttempt {
    NSInteger attempt = _captureAttempt;
    dispatch_async(_sessionQueue, ^{
        AVCapturePhotoSettings *settings;
        if (attempt <= 1) {
            settings = [AVCapturePhotoSettings photoSettingsWithFormat:
                @{AVVideoCodecKey: AVVideoCodecTypeJPEG}];
        } else {
            settings = [AVCapturePhotoSettings photoSettings];
        }
        if (attempt == 0) {
            AVCapturePhotoQualityPrioritization allowed =
                self->_photoOutput.maxPhotoQualityPrioritization;
            settings.photoQualityPrioritization =
                MIN(AVCapturePhotoQualityPrioritizationQuality, allowed);
            // 不启用 48MP 超高分，也不抬 highResolution：12MP 直接出图，
            // 快门到成像从 2 秒降到 0.4 秒左右。
            settings.highResolutionPhotoEnabled = NO;
        }
        if ([self->_device hasFlash] &&
            [self->_photoOutput.supportedFlashModes
                containsObject:@(self->_flashMode)]) {
            settings.flashMode = self->_flashMode;
        }
        AVCaptureConnection *connection =
            [self->_photoOutput connectionWithMediaType:AVMediaTypeVideo];
        if (connection.isVideoOrientationSupported) {
            connection.videoOrientation = AVCaptureVideoOrientationPortrait;
        }
        int dimsWidth = 0, dimsHeight = 0;
        if (WNCiOS16OrLater()) {
            dimsWidth = settings.maxPhotoDimensions.width;
            dimsHeight = settings.maxPhotoDimensions.height;
        }
        WNCLogAlways(@"capture attempt %ld codecTypes=%@ maxDims=%dx%d",
                     (long)attempt,
                     self->_photoOutput.availablePhotoCodecTypes,
                     dimsWidth, dimsHeight);
        @try {
            [self->_photoOutput capturePhotoWithSettings:settings delegate:self];
        } @catch (NSException *exception) {
            WNCLogAlways(@"capture attempt %ld exception %@: %@",
                         (long)attempt, exception.name, exception.reason);
            if (attempt < 2) {
                self->_captureAttempt = attempt + 1;
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self capturePhotoAttempt];
                });
                return;
            }
            self->_capturing = NO;
            NSString *reason = exception.reason ?: exception.name ?: @"未知错误";
            dispatch_async(dispatch_get_main_queue(), ^{
                [self showFailureAlert:[NSString stringWithFormat:
                    @"拍照失败：%@", reason]];
            });
        }
    });
}

- (void)captureOutput:(AVCapturePhotoOutput *)output
    didFinishProcessingPhoto:(AVCapturePhoto *)photo
                       error:(NSError *)error {
    NSData *data = error ? nil : [photo fileDataRepresentation];
    WNCLogAlways(@"photo captured attempt=%ld bytes=%lu error=%@",
                 (long)_captureAttempt, (unsigned long)data.length, error);
    if (!data && _captureAttempt < 2 && !_discardResult) {
        _captureAttempt++;
        [self capturePhotoAttempt];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_capturing = NO;
        if (self->_discardResult) return;
        if (!data) {
            [self showFailureAlert:@"拍照失败，再试一次。"];
            return;
        }
        // 这里只做预览，不写相册：用户可能马上点「取消」，
        // 之前取消后照片还在相册里、开关关掉也照样存，就是这么来的。
        UIImage *image = [UIImage imageWithData:data];
        // 拍照永远留在自己的预览页，给「取消 / 发送」两个键。
        [self showReviewForImage:image data:data];
    });
}

#pragma mark Video recording

- (void)startRecording {
    if (!_session.isRunning || !_movieOutput) return;
    // 最后一层兜底：万一音频连接在这一刻还是 nil，就不能直接开录，
    // 否则用户拿到的是无声视频。这里同步在 sessionQueue 上补一次，
    // 补完再回主线程真正按快门。
    if ([_movieOutput connectionWithMediaType:AVMediaTypeAudio] == nil) {
        dispatch_async(_sessionQueue, ^{
            [self ensureAudioTrackLocked];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self beginRecordingNow];
            });
        });
        return;
    }
    [self beginRecordingNow];
}

- (void)beginRecordingNow {
    if (!_session.isRunning || !_movieOutput || _recording) return;
    NSString *name = [NSString stringWithFormat:@"WeChatNativeCam-%@.mov",
        [[NSUUID UUID] UUIDString]];
    _movieURL = [NSURL fileURLWithPath:
        [NSTemporaryDirectory() stringByAppendingPathComponent:name]];
    AVCaptureConnection *connection =
        [_movieOutput connectionWithMediaType:AVMediaTypeVideo];
    if (connection.isVideoOrientationSupported) {
        connection.videoOrientation = AVCaptureVideoOrientationPortrait;
    }
    AVCaptureConnection *audioConn =
        [_movieOutput connectionWithMediaType:AVMediaTypeAudio];
    if (audioConn) {
        audioConn.enabled = YES;
    }
    // 静音的那几次（日志里 peak=0.0082 对 peak=0.92）共同点是：录制那一刻
    // 虽然 audioConn 在、audioInput 也在，但音频会话被系统断开了又没重激活，
    // 麦克风不出样本帧，于是 AAC 编码器录到的是全零。
    // 这里在按快门这一刻再确认一次「会话是真的 active」，不 active 就重设
    // 并重启 session，宁可多等 200ms，也不录出静音文件。
    AVAudioSession *audio = [AVAudioSession sharedInstance];
    // AVAudioSession 没有 isActive 属性，用 category 是否还是 PlayAndRecord
    // 判断会话有没有被微信改掉（真被改掉时 category 会变成 Playback）。
    if (![audio.category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
        WNCLogAlways(@"⛔ audio session lost at shutter (cat=%@), rearming",
                     audio.category);
        WNCAudioSessionReady(YES);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.2 * NSEC_PER_SEC)),
                       _sessionQueue, ^{
            if (self->_session.isRunning) {
                [self->_session stopRunning];
                [self->_session startRunning];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [self recordAfterRearm];
            });
        });
        return;
    }
    WNCLogAlways(@"start recording audioConn=%d audioIn=%d sessionActive=%d",
                 (int)(audioConn != nil), (int)[self hasAudioInputLocked],
                 (int)audio.isOtherAudioPlaying);
    [_movieOutput startRecordingToOutputFileURL:_movieURL
                              recordingDelegate:self];
}

// 音频会话刚被重设后真正开录：再确认一次连接，然后按快门。
- (void)recordAfterRearm {
    if (!_session.isRunning || !_movieOutput || _recording) return;
    [self beginRecordingNow];
}

- (void)captureOutput:(AVCaptureFileOutput *)output
    didStartRecordingToOutputFileAtURL:(NSURL *)fileURL
                       fromConnections:(NSArray<AVCaptureConnection *> *)connections {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_recording = YES;
        self->_recordStart = [NSDate date];
        self->_timerLabel.hidden = NO;
        self->_timerLabel.text = @"00:00";
        [self refreshModeUI];
        self->_recordTimer = [NSTimer
            scheduledTimerWithTimeInterval:0.5
                                    target:self
                                  selector:@selector(updateTimer)
                                  userInfo:nil
                                   repeats:YES];
    });
}

- (void)updateTimer {
    NSTimeInterval elapsed = -[_recordStart timeIntervalSinceNow];
    NSInteger total = (NSInteger)elapsed;
    _timerLabel.text = [NSString stringWithFormat:@"%02ld:%02ld",
                        (long)(total / 60), (long)(total % 60)];
}

- (void)captureOutput:(AVCaptureFileOutput *)output
    didFinishRecordingToOutputFileAtURL:(NSURL *)outputFileURL
                        fromConnections:(NSArray<AVCaptureConnection *> *)connections
                                  error:(NSError *)error {
    BOOL success = !error ||
        [error.userInfo[AVErrorRecordingSuccessfullyFinishedKey] boolValue];
    WNCLog(@"video finished success=%d error=%@", success, error);
    // 落盘后立刻校验音轨：没有音轨就说明音频会话/连接被微信抢走了，
    // 这个日志一开就能定位，不用等用户听出来。
    AVURLAsset *probe = [AVURLAsset URLAssetWithURL:outputFileURL options:nil];
    NSArray *audioTracks =
        [probe tracksWithMediaType:AVMediaTypeAudio];
    NSArray *videoTracks =
        [probe tracksWithMediaType:AVMediaTypeVideo];
    WNCLogAlways(@"recording probe audioTracks=%lu videoTracks=%lu dur=%.2f",
                 (unsigned long)audioTracks.count,
                 (unsigned long)videoTracks.count,
                 CMTimeGetSeconds(probe.duration));
    if (success && videoTracks.count > 0 && audioTracks.count == 0) {
        WNCLogAlways(@"⚠️ video recorded WITHOUT audio track");
    }
    // 有音轨 ≠ 有声音。日志里 09:03:04 那次 audioTracks=1 但 peak=0.0082，
    // 就是音轨在、内容全零。这里直接解码首段数一下峰值，静音立刻能看见。
    if (success && audioTracks.count > 0) {
        float peak = [self measureAudioPeakForURL:outputFileURL];
        WNCLogAlways(@"recording peak=%.4f (%@)", peak,
                     peak < 0.02 ? @"⚠️ 近乎静音" : @"ok");
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self->_recordTimer invalidate];
        self->_recordTimer = nil;
        self->_recording = NO;
        self->_timerLabel.hidden = YES;
        [self refreshModeUI];
        if (self->_discardResult) {
            [[NSFileManager defaultManager] removeItemAtURL:outputFileURL
                                                      error:nil];
            [self dismissViewControllerAnimated:YES completion:^{
                [self dismissInterceptedPageWithCompletion:nil];
            }];
            return;
        }
        if (!success) {
            // 多半是录制中途相机被抢走。这里必须把 session 收掉，
            // 否则摄像头/麦克风一直被我们占着（绿点不灭、重开相机必提示被占用）。
            [self teardownCapture];
            [self showFailureAlert:@"录像没录成功（相机被别的 App 抢走过），回聊天再试一次。"];
            return;
        }
        // 录像不再交给微信发送（微信那条管线会丢音轨）：直接存进系统相册，
        // 收掉相机回聊天，提示用户从相册选它发送 —— 原样上传，带声音。
        [self finishVideoToAlbumAndExit:outputFileURL];
    });
}

#pragma mark Save to album (original file, untouched)

- (void)performAlbumChange:(void (^)(void))change {
    PHAuthorizationStatus status =
        [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
    if (status == PHAuthorizationStatusAuthorized ||
        status == PHAuthorizationStatusLimited) {
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:change
                                          completionHandler:
            ^(BOOL success, NSError *error) {
                WNCLog(@"save to album success=%d error=%@", success, error);
            }];
    } else if (status == PHAuthorizationStatusNotDetermined) {
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly
                                                   handler:
            ^(PHAuthorizationStatus s) {
                if (s == PHAuthorizationStatusAuthorized ||
                    s == PHAuthorizationStatusLimited) {
                    [[PHPhotoLibrary sharedPhotoLibrary]
                        performChanges:change completionHandler:nil];
                }
            }];
    }
}

- (void)savePhotoDataToAlbum:(NSData *)data {
    [self performAlbumChange:^{
        PHAssetCreationRequest *request =
            [PHAssetCreationRequest creationRequestForAsset];
        [request addResourceWithType:PHAssetResourceTypePhoto
                                data:data
                             options:nil];
    }];
}

- (void)saveVideoToAlbum:(NSURL *)url {
    [self performAlbumChange:^{
        [PHAssetChangeRequest creationRequestForAssetFromVideoAtFileURL:url];
    }];
}

#pragma mark Hand back to WeChat (directly into the chat)

- (NSArray *)deliveryCandidates {
    if (_cachedCandidates) return _cachedCandidates;
    NSMutableArray *candidates = [NSMutableArray array];
    void (^add)(id) = ^(id obj) {
        if (obj && obj != self && ![candidates containsObject:obj]) {
            [candidates addObject:obj];
        }
    };
    for (NSString *key in @[@"delegate", @"cameraDelegate", @"captureDelegate",
                            @"sightDelegate", @"mediaDelegate"]) {
        @try { add([self.interceptedPage valueForKey:key]); }
        @catch (__unused NSException *exception) {}
    }
    add(self.presenter);
    add(self.interceptedPage.presentingViewController);
    for (UIViewController *vc in
         self.presenter.navigationController.viewControllers) {
        add(vc);
    }
    for (UIViewController *vc in
         self.interceptedPage.presentingViewController
             .navigationController.viewControllers) {
        add(vc);
    }
    UIViewController *parent = self.presenter.parentViewController;
    while (parent) { add(parent); parent = parent.parentViewController; }
    add(self.interceptedPage);
    return candidates;
}

// Fill one argument of a discovered delegate method based on its label.
- (id)argumentForLabel:(NSString *)label
               isVideo:(BOOL)isVideo
                 image:(UIImage *)image
                  data:(NSData *)data
                   url:(NSURL *)url
                  info:(NSDictionary *)info
               isFirst:(BOOL)isFirst {
    if ([label.lowercaseString containsString:@"thumb"]) return image;
    NSString *l = label.lowercaseString;
    if ([l containsString:@"picker"]) return self;
    if ([l containsString:@"viewcontroller"] ||
        [l containsString:@"controller"]) {
        return self.interceptedPage;
    }
    if ([l containsString:@"info"] || [l containsString:@"dict"]) return info;
    if ([l containsString:@"image"] || [l containsString:@"photo"] ||
        [l containsString:@"picture"]) {
        return image;
    }
    if ([l containsString:@"path"]) return url.path;
    if ([l containsString:@"url"]) return url;
    if ([l containsString:@"video"] || [l containsString:@"movie"] ||
        [l containsString:@"media"]) {
        return isVideo ? (id)url : (id)image;
    }
    if ([l containsString:@"data"]) return data;
    if (isFirst) return self.interceptedPage;
    return nil;
}

// WeChat's camera delegate method names change between versions and are
// not public, so discover them at runtime: scan candidate objects for
// methods that look like a capture-finished callback, log them (debug
// log), and call the best match. Known selector shapes are tried first.
- (BOOL)deliverMediaIsVideo:(BOOL)isVideo
                      image:(UIImage *)image
                       data:(NSData *)data
                        url:(NSURL *)url {
    NSDictionary *info = isVideo
        ? @{UIImagePickerControllerMediaType: @"public.movie",
            UIImagePickerControllerMediaURL: url ?: [NSNull null]}
        : @{UIImagePickerControllerMediaType: @"public.image",
            UIImagePickerControllerOriginalImage: image ?: [NSNull null]};
    // 0) 先走微信相机页 delegate 的 typed 回调（dump 已确认 ImageController
    //    实现了 onSightPictureTaken / onShortVideoTaken）。它接手后微信自己
    //    弹预览 + 发送按钮，不再需要我们去猜私有 info 字典。
    UIImage *thumbForSight = isVideo ? [self videoThumbIfNeeded:YES url:url] : nil;
    if ([self deliverViaSightDelegateIsVideo:isVideo image:image data:data
                                          url:url thumb:thumbForSight]) {
        return YES;
    }

    NSArray *candidates = [self deliveryCandidates];
    for (id target in candidates) {
        WNCLogAlways(@"delivery candidate %@", NSStringFromClass([target class]));
    }

    // 1) Known selector shapes.
    NSArray<NSString *> *known = isVideo
        ? @[@"sightViewController:didFinishPickingVideo:",
            @"cameraViewController:didFinishPickingVideo:",
            @"didFinishCaptureVideo:", @"onCaptureVideo:", @"sendVideo:"]
        : @[@"sightViewController:didFinishPickingImage:",
            @"cameraViewController:didFinishPickingImage:",
            @"cameraController:didFinishCaptureImage:",
            @"captureViewController:didFinishCaptureImage:",
            @"didFinishCaptureImage:", @"onCaptureImage:",
            @"didTakePhoto:", @"sendImage:"];
    for (id target in candidates) {
        for (NSString *name in known) {
            SEL selector = NSSelectorFromString(name);
            if (![target respondsToSelector:selector]) continue;
            NSArray<NSString *> *labels =
                [name componentsSeparatedByString:@":"];
            NSMutableArray *args = [NSMutableArray array];
            for (NSInteger i = 0; i < (NSInteger)labels.count - 1; i++) {
                id arg = [self argumentForLabel:labels[i] isVideo:isVideo
                                          image:image data:data url:url
                                           info:info isFirst:(i == 0)];
                [args addObject:arg ?: [NSNull null]];
            }
            if ([self callTarget:target selector:selector args:args]) {
                WNCLogAlways(@"delivered %@ via %@ %@",
                       isVideo ? @"video" : @"photo",
                       NSStringFromClass([target class]), name);
                return YES;
            }
        }
    }

    // 2) Runtime discovery of WeChat's own capture-finished callback.
    for (id target in candidates) {
        NSString *best = [self bestCaptureCallbackOn:target isVideo:isVideo];
        if (!best) continue;
        SEL selector = NSSelectorFromString(best);
        NSArray<NSString *> *labels = [best componentsSeparatedByString:@":"];
        NSMutableArray *args = [NSMutableArray array];
        for (NSInteger i = 0; i < (NSInteger)labels.count - 1; i++) {
            id arg = [self argumentForLabel:labels[i] isVideo:isVideo
                                      image:image data:data url:url
                                       info:info isFirst:(i == 0)];
            [args addObject:arg ?: [NSNull null]];
        }
        if ([self callTarget:target selector:selector args:args]) {
            WNCLogAlways(@"delivered %@ via discovered %@ %@",
                   isVideo ? @"video" : @"photo",
                   NSStringFromClass([target class]), best);
            return YES;
        }
    }
    // 3) Feed it back into WeChat's camera page itself and trigger
    //    the page's own send/done action.
    if (isVideo && [self injectVideoIntoCameraPage:url thumb:image]) {
        WNCLogAlways(@"delivered video via camera page injection");
        return YES;
    }
    WNCLogAlways(@"no WeChat delegate accepted the %@",
                 isVideo ? @"video" : @"photo");
    return NO;
}

- (BOOL)injectVideoIntoCameraPage:(NSURL *)url thumb:(UIImage *)thumb {
    UIViewController *page = self.interceptedPage;
    if (!page) return NO;
    BOOL setAny = NO;
    NSDictionary *values = @{
        @"videoPath": url.path ?: @"",
        @"moviePath": url.path ?: @"",
        @"mediaPath": url.path ?: @"",
        @"filePath": url.path ?: @"",
        @"sightVideoPath": url.path ?: @"",
        @"videoURL": url,
        @"movieURL": url,
    };
    for (NSString *key in values) {
        NSString *setter = [NSString stringWithFormat:@"set%@%@:",
            [[key substringToIndex:1] uppercaseString],
            [key substringFromIndex:1]];
        if ([page respondsToSelector:NSSelectorFromString(setter)]) {
            @try {
                [page setValue:values[key] forKey:key];
                setAny = YES;
                WNCLogAlways(@"set camera page %@ = %@", key, values[key]);
            } @catch (__unused NSException *exception) {}
        }
    }
    if (thumb) {
        for (NSString *key in @[@"thumbImage", @"thumbnailImage",
                                @"coverImage"]) {
            NSString *setter = [NSString stringWithFormat:@"set%@%@:",
                [[key substringToIndex:1] uppercaseString],
                [key substringFromIndex:1]];
            if ([page respondsToSelector:NSSelectorFromString(setter)]) {
                @try { [page setValue:thumb forKey:key]; }
                @catch (__unused NSException *exception) {}
            }
        }
    }
    if (!setAny) return NO;
    for (NSString *name in @[@"onDone", @"onSend", @"sendButtonClicked",
                             @"didClickSendButton", @"confirmSend",
                             @"onConfirm", @"doneButtonClicked"]) {
        SEL selector = NSSelectorFromString(name);
        if ([page respondsToSelector:selector]) {
            @try {
                ((void (*)(id, SEL))objc_msgSend)(page, selector);
                WNCLogAlways(@"triggered camera page %@", name);
                return YES;
            } @catch (__unused NSException *exception) {}
        }
    }
    NSString *best = [self bestCaptureCallbackOn:page isVideo:YES];
    if (best) {
        SEL selector = NSSelectorFromString(best);
        NSArray<NSString *> *labels = [best componentsSeparatedByString:@":"];
        NSMutableArray *args = [NSMutableArray array];
        NSDictionary *info = @{UIImagePickerControllerMediaType: @"public.movie",
                               UIImagePickerControllerMediaURL: url};
        for (NSInteger i = 0; i < (NSInteger)labels.count - 1; i++) {
            id arg = [self argumentForLabel:labels[i] isVideo:YES
                                      image:thumb data:nil url:url
                                       info:info isFirst:(i == 0)];
            [args addObject:arg ?: [NSNull null]];
        }
        return [self callTarget:page selector:selector args:args];
    }
    return NO;
}

- (BOOL)callTarget:(id)target selector:(SEL)selector args:(NSArray *)args {
    // Only call when every argument is an object type we can fill.
    Method method = class_getInstanceMethod([target class], selector);
    if (!method) return NO;
    NSUInteger argCount = method_getNumberOfArguments(method);
    if (argCount != args.count + 2) return NO;
    for (NSUInteger i = 2; i < argCount; i++) {
        char *type = method_copyArgumentType(method, (unsigned int)i);
        BOOL isObject = type && type[0] == '@';
        if (type) free(type);
        if (!isObject) return NO;
    }
    @try {
        id a0 = args.count > 0 && args[0] != [NSNull null] ? args[0] : nil;
        id a1 = args.count > 1 && args[1] != [NSNull null] ? args[1] : nil;
        id a2 = args.count > 2 && args[2] != [NSNull null] ? args[2] : nil;
        id a3 = args.count > 3 && args[3] != [NSNull null] ? args[3] : nil;
        switch (args.count) {
            case 0:
                ((void (*)(id, SEL))objc_msgSend)(target, selector);
                break;
            case 1:
                ((void (*)(id, SEL, id))objc_msgSend)(target, selector, a0);
                break;
            case 2:
                ((void (*)(id, SEL, id, id))objc_msgSend)(
                    target, selector, a0, a1);
                break;
            case 3:
                ((void (*)(id, SEL, id, id, id))objc_msgSend)(
                    target, selector, a0, a1, a2);
                break;
            default:
                ((void (*)(id, SEL, id, id, id, id))objc_msgSend)(
                    target, selector, a0, a1, a2, a3);
                break;
        }
        return YES;
    } @catch (NSException *exception) {
        WNCLog(@"call %@ failed: %@", NSStringFromSelector(selector), exception);
        return NO;
    }
}

- (UIImage *)videoThumbIfNeeded:(BOOL)isVideo url:(NSURL *)url {
    if (!isVideo || !url) return nil;
    return [self thumbnailForVideoURL:url];
}

// 微信相机页自己那套 delegate（日志里 dump 出来的协议
// MMSightCameraViewControllerDelegate）用的是参数可读的 typed 方法，不需要
// 私有 info 字典，比瞎猜 MMImagePickerManager 安全得多：
//   onSightPictureTaken:imageData:withFrontCamera:editImageAttr:
//   onShortVideoTaken:thumbImg:editVideoAttr:paramModel:
//   onShortVideoTakenHasSavedToLibrary:thumbImg:editVideoAttr:paramModel:
// 探针：微信自己（切回微信相机后拍视频）投递时，把 editVideoAttr 的真实
// 类名和内容打进日志。下一版就按这个类去构造，而不是像 0.4.27 那样塞字典。
static void WNCInstallEditAttrLogger(id delegate) {
    static BOOL installed = NO;
    if (installed || !delegate) return;
    SEL sel = NSSelectorFromString(
        @"onShortVideoTaken:thumbImg:editVideoAttr:paramModel:");
    Method method = class_getInstanceMethod([delegate class], sel);
    if (!method) return;
    installed = YES;
    IMP original = method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(
        ^(id target, id path, id thumb, id attr, id model) {
            WNCLogAlways(@"WX self-deliver attrClass=%@ modelClass=%@ attr=%@",
                         attr ? NSStringFromClass([attr class]) : @"nil",
                         model ? NSStringFromClass([model class]) : @"nil", attr);
            ((void (*)(id, SEL, id, id, id, id))original)(
                target, sel, path, thumb, attr, model);
        });
    method_setImplementation(method, replacement);
    WNCLogAlways(@"installed edit attr logger on %@",
                 NSStringFromClass([delegate class]));
}

#pragma mark 投递（微信发送侧丢音轨的修法）

// 读音频轨的真实编码参数。微信那条发送管线只认 AAC-LC 44.1k/48k 立体声，
// 其它一律按「没有可用音频」处理，转码时就把轨丢了。
- (NSString *)audioTrackDescForURL:(NSURL *)url {
    if (!url) return @"none";
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    if (!track) return @"none";
    NSArray *formats = track.formatDescriptions;
    if (!formats.count) return @"no-format-desc";
    CMAudioFormatDescriptionRef desc =
        (__bridge CMAudioFormatDescriptionRef)formats.firstObject;
    const AudioStreamBasicDescription *asbd =
        CMAudioFormatDescriptionGetStreamBasicDescription(desc);
    if (!asbd) return @"no-asbd";
    return [NSString stringWithFormat:@"codec=%c%c%c%c rate=%.0f ch=%u bits=%u",
            (char)((asbd->mFormatID >> 24) & 0xFF),
            (char)((asbd->mFormatID >> 16) & 0xFF),
            (char)((asbd->mFormatID >> 8) & 0xFF),
            (char)(asbd->mFormatID & 0xFF),
            asbd->mSampleRate, (unsigned)asbd->mChannelsPerFrame,
            (unsigned)asbd->mBitsPerChannel];
}

// 把源文件重编码成微信绝对认的标准 mp4：H.264 + AAC-LC 44.1k 立体声，
// moov 前置。原画质下载会慢一点，但这条管子走的是系统编码器，
// 音轨 100% 在里面，不像 passthrough 那样带着源里的怪参数。
- (NSURL *)reencodeMp4WithAudioForURL:(NSURL *)url {
    if (!url) return nil;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    NSString *outName = [[[url.lastPathComponent stringByDeletingPathExtension]
                          stringByAppendingString:@"-std"] stringByAppendingPathExtension:@"mp4"];
    NSURL *out = [NSURL fileURLWithPath:
        [NSTemporaryDirectory() stringByAppendingPathComponent:outName]];
    [[NSFileManager defaultManager] removeItemAtURL:out error:nil];
    AVAssetExportSession *exporter =
        [AVAssetExportSession exportSessionWithAsset:asset
                                          presetName:AVAssetExportPresetHighestQuality];
    if (!exporter) {
        WNCLogAlways(@"⚠️ no HighestQuality export session");
        return nil;
    }
    exporter.outputURL = out;
    exporter.outputFileType = AVFileTypeMPEG4;
    exporter.shouldOptimizeForNetworkUse = YES;
    // 强制出声：源里音频轨存在的话必须一起编进去。
    if ([[asset tracksWithMediaType:AVMediaTypeAudio] count] > 0) {
        exporter.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithmSpectral;
    }
    __block BOOL finished = NO;
    dispatch_semaphore_t sema = dispatch_semaphore_create(0);
    [exporter exportAsynchronouslyWithCompletionHandler:^{
        finished = YES;
        dispatch_semaphore_signal(sema);
    }];
    dispatch_semaphore_wait(sema,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(45.0 * NSEC_PER_SEC)));
    if (!finished) {
        WNCLogAlways(@"⚠️ reencode timeout, cancelling");
        [exporter cancelExport];
        return nil;
    }
    if (exporter.status != AVAssetExportSessionStatusCompleted) {
        WNCLogAlways(@"⚠️ reencode failed status=%ld err=%@",
                     (long)exporter.status, exporter.error);
        return nil;
    }
    if (![self urlHasAudioTrack:out]) {
        WNCLogAlways(@"⚠️ reencoded mp4 has no audio track");
        return nil;
    }
    WNCLogAlways(@"✅ reencoded std mp4 %@ %@", out.lastPathComponent,
                 [self audioTrackDescForURL:out]);
    return out;
}

// 微信建「小视频」消息时要读的元数据字典。之前传 nil，微信按默认
// 「无音频」处理，转码只搬视频轨 —— 这就是文件有声音、发出去没声音的原因。
- (NSDictionary *)editVideoAttrForURL:(NSURL *)url thumb:(UIImage *)thumb {
    if (!url) return nil;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    double secs = CMTimeGetSeconds(asset.duration);
    if (!isfinite(secs) || secs < 0) secs = 0;
    AVAssetTrack *vt = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    CGSize size = vt ? vt.naturalSize : CGSizeZero;
    if (vt && vt.preferredTransform.b != 0) {
        size = CGSizeMake(size.height, size.width);   // 竖拍要换回来
    }
    NSNumber *fileSize = [[[NSFileManager defaultManager]
        attributesOfItemAtPath:url.path error:nil] objectForKey:NSFileSize] ?: @0;
    NSMutableDictionary *attr = [NSMutableDictionary dictionary];
    attr[@"videoPath"] = url.path;
    attr[@"videoURL"] = url;
    attr[@"duration"] = @(secs);
    attr[@"videoDuration"] = @(secs);
    attr[@"fileSize"] = fileSize;
    attr[@"videoSize"] = fileSize;
    attr[@"width"] = @(size.width);
    attr[@"height"] = @(size.height);
    attr[@"hasAudio"] = @YES;
    attr[@"audioDuration"] = @(secs);
    attr[@"isFrontCamera"] = @(_isFront);
    attr[@"frontCamera"] = @(_isFront);
    if (thumb) {
        attr[@"thumbImage"] = thumb;
        attr[@"thumbImg"] = thumb;
    }
    WNCLogAlways(@"editVideoAttr dur=%.2f size=%.0fx%.0f bytes=%@ audio=%@",
                 secs, size.width, size.height, fileSize,
                 [self audioTrackDescForURL:url]);
    return attr;
}

// 参数模型：优先用相机页自己那份（带着报告参数），没有就新建一份，
// 再把所有跟声音/时长/尺寸有关的属性按真实值填上，别留「0 = 没声音」。
- (id)paramModelForURL:(NSURL *)url {
    UIViewController *page = self.interceptedPage;
    id model = nil;
    @try { model = [page valueForKey:@"reportModel"]; }
    @catch (__unused NSException *e) {}
    if (model) {
        // 相机页自带的那份原样用，别改它的字段，改坏了微信建消息会崩。
        WNCLogAlways(@"param model reuse %@", NSStringFromClass([model class]));
        return model;
    }
    {
        Class modelClass = NSClassFromString(@"MMShortVideoParamModel");
        if (!modelClass) {
            WNCLogAlways(@"⚠️ MMShortVideoParamModel missing");
            return nil;
        }
        @try { model = [[modelClass alloc] init]; }
        @catch (__unused NSException *e) { return nil; }
    }
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    double secs = CMTimeGetSeconds(asset.duration);
    unsigned int count = 0;
    objc_property_t *props = class_copyPropertyList([model class], &count);
    for (unsigned int i = 0; i < count; i++) {
        NSString *name = [NSString stringWithUTF8String:property_getName(props[i])];
        NSString *lower = name.lowercaseString;
        char type = property_getAttributes(props[i])[1];
        WNCLogAlways(@"param prop %@ type=%c", name, type);
        @try {
            BOOL isNum = (type == 'i' || type == 'I' || type == 'q' || type == 'Q' ||
                          type == 'l' || type == 'L' || type == 's' || type == 'S' ||
                          type == 'f' || type == 'd' || type == 'B' || type == 'c');
            if (!isNum) continue;
            if ([lower containsString:@"audio"] || [lower containsString:@"sound"] ||
                [lower containsString:@"voice"]) {
                BOOL mute = [lower containsString:@"mute"] || [lower containsString:@"disable"];
                [model setValue:@(!mute) forKey:name];      // 有声音
            } else if ([lower containsString:@"duration"] || [lower containsString:@"time"]) {
                [model setValue:@(secs) forKey:name];
            }
        } @catch (__unused NSException *e) {}
    }
    if (props) free(props);
    WNCLogAlways(@"param model %@ filled dur=%.2f", NSStringFromClass([model class]), secs);
    return model;
}

- (BOOL)deliverViaSightDelegateIsVideo:(BOOL)isVideo
                                 image:(UIImage *)image
                                  data:(NSData *)data
                                   url:(NSURL *)url
                                 thumb:(UIImage *)thumb {
    UIViewController *page = self.interceptedPage;
    NSMutableArray *targets = [NSMutableArray array];
    @try {
        id delegate = [page valueForKey:@"delegate"];
        if (delegate) [targets addObject:delegate];
    } @catch (__unused NSException *exception) {}
    for (id candidate in [self deliveryCandidates]) {
        if (candidate && ![targets containsObject:candidate]) {
            [targets addObject:candidate];
        }
    }


    for (id target in targets) {
        if (isVideo) {
            NSString *path = url.path ?: @"";
            NSArray<NSString *> *selectors = @[
                @"onShortVideoTaken:thumbImg:editVideoAttr:paramModel:",
                @"onShortVideoTakenHasSavedToLibrary:thumbImg:editVideoAttr:paramModel:",
            ];
            // editVideoAttr 必须是微信自己那个类（MMEditVideoAttr 之类），
            // 我们塞 NSDictionary 进去它当对象用 → 点发送直接闪退。这里传
            // nil，让微信自己建；音频能否留下交给标准 mp4 格式去解决。
            id editAttr = nil;
            id paramModel = [self paramModelForURL:url];
            WNCInstallEditAttrLogger(target);
            for (NSString *name in selectors) {
                SEL selector = NSSelectorFromString(name);
                if (![target respondsToSelector:selector]) continue;
                @try {
                    ((void (*)(id, SEL, id, id, id, id))objc_msgSend)(
                        target, selector, path, thumb, editAttr, paramModel);
                    WNCLogAlways(@"delivered video via %@ %@ model=%@ attr=nil",
                                 NSStringFromClass([target class]), name,
                                 paramModel ? NSStringFromClass([paramModel class]) : @"nil");
                    return YES;
                } @catch (NSException *exception) {
                    WNCLogAlways(@"sight delegate %@ threw %@: %@",
                                 name, exception.name, exception.reason);
                }
            }
        } else {
            SEL selector = NSSelectorFromString(
                @"onSightPictureTaken:imageData:withFrontCamera:editImageAttr:");
            if (![target respondsToSelector:selector]) continue;
            @try {
                ((void (*)(id, SEL, id, id, BOOL, id))objc_msgSend)(
                    target, selector, image, data, self->_isFront, nil);
                WNCLogAlways(@"delivered photo via %@",
                             NSStringFromClass([target class]));
                return YES;
            } @catch (NSException *exception) {
                WNCLogAlways(@"sight photo delegate threw %@: %@",
                             exception.name, exception.reason);
            }
        }
    }
    return NO;
}

- (NSString *)bestCaptureCallbackOn:(id)target isVideo:(BOOL)isVideo {
    NSString *best = nil;
    NSInteger bestScore = 0;
    Class cls = [target class];
    while (cls && cls != [NSObject class] &&
           cls != [UIViewController class] &&
           cls != [UIResponder class]) {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            NSString *name = NSStringFromSelector(
                method_getName(methods[i]));
            NSString *l = name.lowercaseString;
            if (![l containsString:@":"]) continue;
            // 微信这些 *WithInfo: 回调要它自己的私有 info 字典，键不对就是
            // 闪退（14:55 日志里 didFinishPickingSightWithInfo: 就是这么崩的）。
            if ([name hasPrefix:@"MMImagePickerManager"] ||
                [l containsString:@"withinfo"]) {
                continue;
            }
            if ([l containsString:@"cancel"] ||
                [l containsString:@"dismiss"] ||
                [l containsString:@"close"] ||
                [l containsString:@"delete"] ||
                [l containsString:@"fail"] ||
                [l containsString:@"error"]) {
                continue;
            }
            if ([l containsString:@"preview"] ||
                [l containsString:@"edit"]) {
                continue;
            }
            BOOL captureWord = [l containsString:@"sight"] ||
                [l containsString:@"camera"] ||
                [l containsString:@"capture"] ||
                [l containsString:@"shoot"] ||
                [l containsString:@"record"];
            BOOL finishWord = [l containsString:@"finish"] ||
                [l containsString:@"complete"] ||
                [l containsString:@"didtake"] ||
                [l containsString:@"didcapture"] ||
                [l containsString:@"didrecord"] ||
                [l containsString:@"done"] ||
                [l containsString:@"send"];
            BOOL mediaWord = isVideo
                ? ([l containsString:@"video"] ||
                   [l containsString:@"movie"] ||
                   [l containsString:@"media"] ||
                   [l containsString:@"sight"])
                : ([l containsString:@"image"] ||
                   [l containsString:@"photo"] ||
                   [l containsString:@"media"]);
            if (!mediaWord || !finishWord) continue;
            NSInteger score = 4 + (captureWord ? 1 : 0) +
                ([l containsString:@"sight"] ? 1 : 0) +
                ([l containsString:@"finish"] ? 1 : 0);
            WNCLogAlways(@"capture callback candidate %@ %@ score=%ld",
                   NSStringFromClass(cls), name, (long)score);
            if (score > bestScore) {
                bestScore = score;
                best = name;
            }
        }
        if (methods) free(methods);
        cls = class_getSuperclass(cls);
    }
    return bestScore >= 4 ? best : nil;
}

#pragma mark Paste into the chat input (reliable direct-to-chat path)

- (UITextView *)findChatInputInView:(UIView *)view {
    if ([view isKindOfClass:[UITextView class]]) {
        UITextView *textView = (UITextView *)view;
        if (textView.isEditable && !textView.hidden) return textView;
    }
    for (UIView *subview in view.subviews) {
        UITextView *found = [self findChatInputInView:subview];
        if (found) return found;
    }
    return nil;
}

// Put the capture on the pasteboard and paste it into the chat input.
// WeChat pops its own "send this image?" confirmation, so it lands
// directly in the current chat with one tap on 发送.
- (BOOL)pasteIntoChatIsVideo:(BOOL)isVideo
                       image:(UIImage *)image
                         url:(NSURL *)url {
    UIViewController *host = [self chatHost];
    UITextView *input = [self findChatInputInView:host.view];
    if (!input) {
        // 微信把相机页顶回来时输入框在更深的窗口里，扫一遍所有窗口
        for (UIWindow *window in UIApplication.sharedApplication.windows) {
            input = [self findChatInputInView:window];
            if (input) break;
        }
    }
    if (!input) {
        WNCLog(@"no chat input found for paste");
        return NO;
    }
    if (isVideo) {
        [UIPasteboard generalPasteboard].items =
            @[@{@"public.file-url": url,
                @"public.movie": url,
                @"com.apple.quicktime-movie": url}];
    } else {
        if (!image) return NO;
        [UIPasteboard generalPasteboard].image = image;
    }
    [input becomeFirstResponder];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [input paste:nil];
        WNCLog(@"pasted %@ into chat input %@",
               isVideo ? @"video" : @"photo",
               NSStringFromClass([input class]));
    });
    return YES;
}

- (UIViewController *)chatHost {
    if (_cachedChatHost) return _cachedChatHost;
    UIViewController *host = self.presenter;
    if (host == self.interceptedPage) {
        host = self.interceptedPage.presentingViewController ?: host;
    }
    while (host.presentedViewController &&
           host.presentedViewController != self.interceptedPage) {
        host = host.presentedViewController;
    }
    if (host && host != self.interceptedPage) _cachedChatHost = host;
    return host;
}

- (void)cacheDeliveryContext {
    [self chatHost];
    if (!_cachedCandidates) {
        _cachedCandidates = [self deliveryCandidates];
    }
}

// After our camera closes, also take WeChat's camera page down so the
// user lands back in the chat, not in WeChat's camera.
- (void)dismissInterceptedPageWithCompletion:(void (^)(void))completion {
    UIViewController *page = self.interceptedPage;
    if (page.presentingViewController) {
        [page dismissViewControllerAnimated:NO completion:completion];
    } else if (page.navigationController &&
               page.navigationController.topViewController == page) {
        [page.navigationController popViewControllerAnimated:NO];
        if (completion) completion();
    } else if (completion) {
        completion();
    }
}

- (void)finishWithImage:(UIImage *)image photoData:(NSData *)data {
    [self cacheDeliveryContext];
    if (gTryAutoSend && image &&
        [self deliverViaSightDelegateIsVideo:NO image:image data:data
                                          url:nil thumb:nil]) {
        [self closeAfterDelivery];
        return;
    }
    BOOL animated = self.interceptedPage.presentingViewController == nil;
    [self dismissViewControllerAnimated:animated completion:^{
        [self dismissInterceptedPageWithCompletion:^{
            BOOL delivered = gTryAutoSend && image &&
                [self pasteIntoChatIsVideo:NO image:image url:nil];
            if (!delivered) {
                if (image) [UIPasteboard generalPasteboard].image = image;
                [self showDoneAlertOn:[self chatHost] isVideo:NO];
            }
        }];
    }];
}

- (UIImage *)thumbnailForVideoURL:(NSURL *)url {
    AVAsset *asset = [AVAsset assetWithURL:url];
    AVAssetImageGenerator *generator =
        [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
    generator.appliesPreferredTrackTransform = YES;
    CGImageRef cgImage = [generator
        copyCGImageAtTime:CMTimeMakeWithSeconds(0.1, 600)
               actualTime:nil
                    error:nil];
    if (!cgImage) return nil;
    UIImage *image = [UIImage imageWithCGImage:cgImage];
    CGImageRelease(cgImage);
    return image;
}

// 解码视频首段音频，返回 0~1 的峰值。用来判断「有音轨但其实全零」。
// 读不到就返回 0，调用方按静音处理更安全。
- (float)measureAudioPeakForURL:(NSURL *)url {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    NSArray<AVAssetTrack *> *audioTracks =
        [asset tracksWithMediaType:AVMediaTypeAudio];
    if (audioTracks.count == 0) return 0.0f;
    AVAssetReader *reader = nil;
    @try {
        reader = [AVAssetReader assetReaderWithAsset:asset error:nil];
    } @catch (__unused NSException *e) {
        return 0.0f;
    }
    if (!reader) return 0.0f;
    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM),
        AVLinearPCMBitDepthKey: @16,
        AVLinearPCMIsFloatKey: @NO,
        AVLinearPCMIsBigEndianKey: @NO,
        AVLinearPCMIsNonInterleaved: @NO,
        AVNumberOfChannelsKey: @1,
        AVSampleRateKey: @8000,
    };
    AVAssetReaderTrackOutput *output = nil;
    @try {
        output = [AVAssetReaderTrackOutput
            assetReaderTrackOutputWithTrack:audioTracks.firstObject
                             outputSettings:settings];
    } @catch (__unused NSException *e) {
        return 0.0f;
    }
    if (!output || ![reader canAddOutput:output]) return 0.0f;
    [reader addOutput:output];
    if (![reader startReading]) return 0.0f;

    float peak = 0.0f;
    NSUInteger sampleCap = 8000 * 8;   // 只看前 8 秒，够判断了
    NSUInteger seen = 0;
    while (seen < sampleCap) {
        CMSampleBufferRef buffer = [output copyNextSampleBuffer];
        if (!buffer) break;
        CMBlockBufferRef block = CMSampleBufferGetDataBuffer(buffer);
        if (block) {
            size_t length = CMBlockBufferGetDataLength(block);
            if (length > 0) {
                int16_t *samples = (int16_t *)malloc(length);
                if (samples) {
                    if (CMBlockBufferCopyDataBytes(block, 0, length, samples) == 0) {
                        size_t count = length / sizeof(int16_t);
                        for (size_t i = 0; i < count && seen < sampleCap; i++) {
                            float v = fabsf(samples[i] / 32768.0f);
                            if (v > peak) peak = v;
                            seen++;
                        }
                    }
                    free(samples);
                }
            }
        }
        CFRelease(buffer);
    }
    [reader cancelReading];
    return peak;
}

- (BOOL)urlHasAudioTrack:(NSURL *)url {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    return [asset tracksWithMediaType:AVMediaTypeAudio].count > 0;
}

// 把 mov 导成标准 mp4，Passthrough 不重编码（音画质原样保留），
// 并且必须确认音轨在结果里。任何一步不成立就返回 nil，让调用方退回 mov。
// 为什么非要做这一步：微信收 .mov 后会走它自己的转码管线，那条管线在
// 某些版本上只搬视频轨，于是「本地有声音、发出去没声音」。
// 换成标准 mp4（H.264/HEVC + AAC，moov 前置）后微信基本是直传，不再重编。
- (NSURL *)ensureMp4WithAudioForURL:(NSURL *)url {
    if (!url) return nil;
    if ([[url.pathExtension lowercaseString] isEqualToString:@"mp4"] &&
        [self urlHasAudioTrack:url]) {
        return url;
    }
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    if ([asset tracksWithMediaType:AVMediaTypeAudio].count == 0) {
        WNCLogAlways(@"⚠️ source has no audio track, skip mp4 export");
        return nil;
    }
    NSString *base = [[url.lastPathComponent stringByDeletingPathExtension]
                      stringByAppendingString:@"-aac"];
    NSURL *out = [NSURL fileURLWithPath:
        [NSTemporaryDirectory() stringByAppendingPathComponent:
            [base stringByAppendingPathExtension:@"mp4"]]];
    [[NSFileManager defaultManager] removeItemAtURL:out error:nil];

    AVAssetExportSession *exporter =
        [AVAssetExportSession exportSessionWithAsset:asset
                                          presetName:AVAssetExportPresetPassthrough];
    if (!exporter) {
        WNCLogAlways(@"⚠️ no passthrough export session");
        return nil;
    }
    exporter.outputURL = out;
    exporter.outputFileType = AVFileTypeMPEG4;
    exporter.shouldOptimizeForNetworkUse = YES;

    __block BOOL done = NO;
    dispatch_semaphore_t sema = dispatch_semaphore_create(0);
    [exporter exportAsynchronouslyWithCompletionHandler:^{
        done = YES;
        dispatch_semaphore_signal(sema);
    }];
    // 最多等 12 秒：4K 10 秒的片子 passthrough 通常 0.3s 内完成，
    // 等这么久只是防挂死，正常不会到。
    dispatch_semaphore_wait(sema,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)));
    if (!done) {
        WNCLogAlways(@"⚠️ mp4 export timeout, cancelling");
        [exporter cancelExport];
        return nil;
    }
    if (exporter.status != AVAssetExportSessionStatusCompleted) {
        WNCLogAlways(@"⚠️ mp4 export failed status=%ld err=%@",
                     (long)exporter.status, exporter.error);
        return nil;
    }
    if (![self urlHasAudioTrack:out]) {
        WNCLogAlways(@"⚠️ exported mp4 lost its audio track");
        [[NSFileManager defaultManager] removeItemAtURL:out error:nil];
        return nil;
    }
    // passthrough 只是换壳，音频参数原样带着；微信的发送管线对
    // 「不是 AAC-LC 44.1/48k 立体声」的源会直接放弃音轨，所以这里再验一次。
    NSString *desc = [self audioTrackDescForURL:out];
    WNCLogAlways(@"passthrough audio desc: %@", desc);
    if (![desc hasPrefix:@"codec=aac "]) {
        WNCLogAlways(@"⚠️ passthrough audio not AAC, reencoding");
        NSURL *std = [self reencodeMp4WithAudioForURL:url];
        if (std) return std;
        WNCLogAlways(@"⚠️ reencode unavailable, keep passthrough");
    }
    WNCLogAlways(@"✅ exported mp4 ok %@ size=%lld",
                 out.lastPathComponent,
                 [[[NSFileManager defaultManager]
                    attributesOfItemAtPath:out.path error:nil]
                    fileSize]);
    return out;
}


- (void)buildReviewOverlayIfNeeded {
    if (_reviewOverlay) return;
    _reviewOverlay = [[UIView alloc] init];
    _reviewOverlay.backgroundColor = [UIColor blackColor];
    _reviewOverlay.hidden = YES;
    [self.view addSubview:_reviewOverlay];

    _reviewImageView = [[UIImageView alloc] init];
    _reviewImageView.contentMode = UIViewContentModeScaleAspectFit;
    _reviewImageView.backgroundColor = [UIColor blackColor];
    [_reviewOverlay addSubview:_reviewImageView];

    _reviewHintLabel = [[UILabel alloc] init];
    _reviewHintLabel.textAlignment = NSTextAlignmentCenter;
    _reviewHintLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.82];
    _reviewHintLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    [_reviewOverlay addSubview:_reviewHintLabel];

    _reviewCancelButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [_reviewCancelButton setTitle:@"取消" forState:UIControlStateNormal];
    _reviewCancelButton.titleLabel.font =
        [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    [_reviewCancelButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _reviewCancelButton.backgroundColor =
        [[UIColor whiteColor] colorWithAlphaComponent:0.16];
    _reviewCancelButton.layer.cornerRadius = 26;
    _reviewCancelButton.layer.borderWidth = 1.0;
    _reviewCancelButton.layer.borderColor =
        [[UIColor whiteColor] colorWithAlphaComponent:0.35].CGColor;
    [_reviewCancelButton addTarget:self action:@selector(reviewCancelTapped)
                  forControlEvents:UIControlEventTouchUpInside];
    [_reviewOverlay addSubview:_reviewCancelButton];

    _reviewSendButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [_reviewSendButton setTitle:@"发送" forState:UIControlStateNormal];
    _reviewSendButton.titleLabel.font =
        [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    [_reviewSendButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _reviewSendButton.backgroundColor =
        [UIColor colorWithRed:0.05 green:0.72 blue:0.29 alpha:1.0];
    _reviewSendButton.layer.cornerRadius = 26;
    [_reviewSendButton addTarget:self action:@selector(reviewSendTapped)
                forControlEvents:UIControlEventTouchUpInside];
    [_reviewOverlay addSubview:_reviewSendButton];
}

- (void)layoutReviewOverlay {
    if (!_reviewOverlay) return;
    _reviewOverlay.frame = self.view.bounds;
    CGFloat w = CGRectGetWidth(self.view.bounds);
    CGFloat h = CGRectGetHeight(self.view.bounds);
    CGFloat safeBottom = 0;
    if (@available(iOS 11.0, *)) {
        safeBottom = self.view.safeAreaInsets.bottom;
    }
    CGFloat buttonH = 52;
    CGFloat buttonW = 128;
    CGFloat buttonY = h - safeBottom - buttonH - 28;
    _reviewCancelButton.frame =
        CGRectMake(24, buttonY, buttonW, buttonH);
    _reviewSendButton.frame =
        CGRectMake(w - buttonW - 24, buttonY, buttonW, buttonH);
    _reviewImageView.frame =
        CGRectMake(0, 0, w, buttonY - 44);
    _reviewHintLabel.frame = CGRectMake(24, 44, w - 48, 22);
}


- (void)showReviewForImage:(UIImage *)image data:(NSData *)data {
    [self buildReviewOverlayIfNeeded];
    _pendingImage = image;
    _pendingData = data;
    _pendingVideoURL = nil;
    _reviewing = YES;
    _reviewImageView.image = image;
    _reviewHintLabel.text = @"发送这张照片，或取消重拍";
    _reviewOverlay.hidden = NO;
    [self.view bringSubviewToFront:_reviewOverlay];
    [self layoutReviewOverlay];
    [self setControlsHiddenForReview:YES];
    WNCLogAlways(@"review photo shown bytes=%lu", (unsigned long)data.length);
}

// 录完之后的一步：后台导出标准 mp4 + 缩略图 + 音量峰值，再回主线程。
// 全部异步，绝不在主线程上跑 AVAssetExportSession。
// 录像收尾：存相册 → 关相机 → 回到聊天 → 在聊天上提示「从相册发送」。
// 走微信自己的 dismissMyselfAnimated: 出口，别手动 dismiss 它的相机页（会闪退）。
- (void)finishVideoToAlbumAndExit:(NSURL *)url {
    WNCLoadPreferences();
    _recording = NO;
    _discardResult = NO;
    _statusLabel.hidden = NO;
    _statusLabel.text = @"已录好，正在存进相册…";
    _shutterButton.enabled = NO;
    WNCLogAlways(@"video finished, saving to album %@ audio=%d",
                 url.lastPathComponent, (int)[self urlHasAudioTrack:url]);
    [self saveVideoToAlbum:url];
    // 立刻交还相机和麦克风：绿点马上灭，微信那边的声音也不会被卡住
    [self teardownCapture];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self presentSavedToAlbumAlert];
    });
}

// 提示弹在我们自己这页上（一定能弹出来），点「回聊天」再收页。
// 之前弹在 chatHost 上：那页常常已经被收掉，弹窗就彻底不出现了。
- (void)presentSavedToAlbumAlert {
    if (_albumAlertShown) return;
    _albumAlertShown = YES;
    _statusLabel.hidden = YES;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"视频已存进系统相册"
                         message:@"点「回聊天」后，在聊天框点右下角 + → 相册，选中这段视频发送。微信不重新压缩，发出去带声音。"
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"回聊天"
                                             style:UIAlertActionStyleDefault
                                           handler:^(__unused UIAlertAction *a) {
        [weakSelf leaveCameraToChat];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
    // 6 秒没人点也自动回聊天，别把相机页挂着
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(6.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (alert.presentingViewController) {
            [alert dismissViewControllerAnimated:NO completion:^{
                __strong typeof(weakSelf) self2 = weakSelf;
                [self2 leaveCameraToChat];
            }];
        }
    });
}

// 收掉我们这页 + 微信相机页，停在聊天。走微信自己的出口，别手动 dismiss。
- (void)leaveCameraToChat {
    WNCLogAlways(@"leave camera to chat");
    gSuppressInterceptUntil = CACurrentMediaTime() + 3.0;
    [self teardownCapture];
    UIViewController *presenting = self.presentingViewController;
    if (presenting) {
        [presenting dismissViewControllerAnimated:NO completion:^{
            [self dismissWeChatCameraPageAndSend];
        }];
    } else {
        [self dismissViewControllerAnimated:NO completion:^{
            [self dismissWeChatCameraPageAndSend];
        }];
    }
}

- (void)showVideoSavedHintOn:(UIViewController *)host {
    while (host && host.presentedViewController) {
        host = host.presentedViewController;
    }
    if (!host) host = [self chatHost];
    while (host && host.presentedViewController) {
        host = host.presentedViewController;
    }
    if (!host) return;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"视频已存进相册"
                         message:@"回聊天后点右下角 + → 相册，选中这段视频发送（微信不重新压缩，发出去带声音）。"
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
                                             style:UIAlertActionStyleDefault
                                           handler:nil]];
    [host presentViewController:alert animated:YES completion:nil];
}

- (void)afterVideoRecorded:(NSURL *)url {
    WNCLoadPreferences();
    _recording = NO;
    _statusLabel.hidden = NO;
    _statusLabel.text = @"正在准备视频…";
    _shutterButton.enabled = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSURL *prepared = [self prepareVideoForDelivery:url];
        UIImage *thumb = [self thumbnailForVideoURL:prepared ?: url];
        float peak = [self measureAudioPeakForURL:prepared ?: url];
        BOOL autoSend = gTryAutoSend;
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_statusLabel.hidden = YES;
            self->_shutterButton.enabled = YES;
            if (autoSend) {
                [self sendPreparedVideo:prepared ?: url thumb:thumb peak:peak];
            } else {
                [self showReviewForPreparedVideo:prepared ?: url
                                         thumb:thumb peak:peak];
            }
        });
    });
}

// 预览页（开关关掉时）直接展示已经导好的文件，点「发送」不用再等。
- (void)showReviewForPreparedVideo:(NSURL *)url thumb:(UIImage *)thumb
                              peak:(float)peak {
    [self buildReviewOverlayIfNeeded];
    _pendingImage = nil;
    _pendingData = nil;
    _pendingVideoURL = url;
    _reviewing = YES;
    _reviewImageView.image = thumb;
    if (peak < 0.02f) {
        _reviewHintLabel.text = @"⚠️ 这段录成静音了（麦克风被打断），点「取消」重录";
        _reviewHintLabel.textColor = [UIColor colorWithRed:1.0 green:0.28
                                                     blue:0.22 alpha:1.0];
    } else {
        _reviewHintLabel.text = @"发送这段视频，或取消重录";
        _reviewHintLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.82];
    }
    _reviewOverlay.hidden = NO;
    [self.view bringSubviewToFront:_reviewOverlay];
    [self layoutReviewOverlay];
    [self setControlsHiddenForReview:YES];
    WNCLogAlways(@"review video shown file=%@ peak=%.3f",
                 url.lastPathComponent, peak);
}

- (void)showReviewForVideoURL:(NSURL *)url {
    [self buildReviewOverlayIfNeeded];
    _pendingImage = nil;
    _pendingData = nil;
    _pendingVideoURL = url;
    _reviewing = YES;
    UIImage *thumb = [self thumbnailForVideoURL:url];
    _reviewImageView.image = thumb;
    // 发送前就把静音这件事摆到脸上：量一下峰值，近乎静音就红字提示，
    // 用户可以直接「取消重录」，不用发出去被人说没声。
    float peak = [self measureAudioPeakForURL:url];
    if (peak < 0.02f) {
        _reviewHintLabel.text = @"⚠️ 这段录成静音了（麦克风被打断），点「取消」重录";
        _reviewHintLabel.textColor = [UIColor colorWithRed:1.0 green:0.28
                                                     blue:0.22 alpha:1.0];
        WNCLogAlways(@"⚠️ review shows SILENT video peak=%.4f", peak);
    } else {
        _reviewHintLabel.text = @"发送这段视频，或取消重录";
        _reviewHintLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.82];
    }
    _reviewOverlay.hidden = NO;
    [self.view bringSubviewToFront:_reviewOverlay];
    [self layoutReviewOverlay];
    [self setControlsHiddenForReview:YES];
    WNCLogAlways(@"review video shown path=%@ peak=%.4f", url.path, peak);
}

- (void)setControlsHiddenForReview:(BOOL)hidden {
    _bottomBar.hidden = hidden;
    _zoomPill.hidden = hidden;
    _videoModeButton.hidden = hidden;
    _photoModeButton.hidden = hidden;
    _shutterButton.hidden = hidden;
    _flipButton.hidden = hidden;
    _closeButton.hidden = hidden;
    _flashButton.hidden = hidden;
    _wechatCameraButton.hidden = hidden;
    // 计时胶囊只在录像中可见；取消预览后 _recording 已是 NO，
    // 之前无条件 unhide 会让拍照模式下冒出一条空的红胶囊。
    _timerLabel.hidden = hidden || !_recording;
    _statusLabel.hidden = YES;
}

- (void)wechatCameraTapped {
    WNCLogAlways(@"switch back to WeChat camera tapped");
    gUseWeChatCamera = YES;
    CFPreferencesSetAppValue((__bridge CFStringRef)@"useWeChatCamera",
                             (__bridge CFPropertyListRef)@YES,
                             (__bridge CFStringRef)kWNCDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kWNCDomain);
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)kWNCPreferencesNotification, NULL, NULL, true);
    // 注意：这里必须先把 session 和页面抓成强引用再进 block。
    // 之前用 weakSelf 在 block 里读 self2->_session，相机页无动画一收，
    // self 立刻 dealloc，weak 变 nil，读 ivar 就变成对空指针取偏移，
    // 表现就是「点一下切回微信相机，微信直接闪退」。
    AVCaptureSession *session = _session;
    UIViewController *page = self.interceptedPage;
    NSArray<AVCaptureSession *> *stopped =
        [gStoppedForeignSessions copy] ?: @[];
    [gStoppedForeignSessions removeAllObjects];
    dispatch_async(_sessionQueue, ^{
        @try {
            if (session.isRunning) [session stopRunning];
        } @catch (__unused NSException *e) {}
    });
    // 只收掉我们自己这一页，把微信相机页原地交回可见。
    // 不去 dismiss 微信那页：手动收它会踩微信自己的相册/发送状态，
    // 真机表现就是「一点切换，微信直接闪退」。
    [self dismissViewControllerAnimated:NO completion:^{
        page.view.alpha = 1;
        [page.view setNeedsLayout];
        // 交还音频会话，让微信自带相机 / 语音条 / 视频号恢复正常发声。
        // 不交还的话我们留着的 PlayAndRecord + DefaultToSpeaker 会让微信
        // 通话类音频全走外放，甚至录不到。
        WNCAudioSessionRelease();
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (AVCaptureSession *foreign in stopped) {
                @try {
                    if (!foreign.isRunning) [foreign startRunning];
                } @catch (__unused NSException *e) {}
            }
            WNCLogAlways(@"restored %lu WeChat sessions for handover",
                         (unsigned long)stopped.count);
        });
    }];
}

- (void)reviewCancelTapped {
    WNCLogAlways(@"review cancelled by user");
    if (_pendingVideoURL) {
        [[NSFileManager defaultManager] removeItemAtURL:_pendingVideoURL error:nil];
    }
    _pendingVideoURL = nil;
    _pendingImage = nil;
    _pendingData = nil;
    _reviewing = NO;
    _reviewOverlay.hidden = YES;
    [self setControlsHiddenForReview:NO];
    [self refreshShutterUI];
}

- (void)reviewSendTapped {
    WNCLoadPreferences();   // 用最新开关状态，避免改了设置还要重开微信
    UIImage *image = _pendingImage;
    NSData *data = _pendingData;
    NSURL *url = _pendingVideoURL;
    BOOL isVideo = url != nil;
    WNCLogAlways(@"review send tapped isVideo=%d", isVideo);
    _reviewing = NO;
    _reviewOverlay.hidden = YES;
    if (isVideo) {
        [self sendPreparedVideo:url thumb:image peak:-1.0f];
        return;
    }
    [self sendPendingMediaIsVideo:NO image:image data:data url:nil];
}

// 点「发送」后的流程：先让微信自己把这段媒体收进待发送队列
// （ImageController 的 typed 回调），再关掉我们的相机、紧接着收掉微信
// 相机页，微信会把队列里的媒体直接发进当前聊天。
// 把刚录的 mov 转成微信绝对能收的标准 mp4：系统编码器重编 H.264 + AAC-LC
// （不是 passthrough，passthrough 会把源里的怪音频参数带过去）。
// 4K 开关打开时保留 4K，关掉时降到 1080p，两个预设都保证音轨是 AAC。
// 这个函数只在后台队列调用，绝不碰 UI。
- (NSURL *)prepareVideoForDelivery:(NSURL *)url {
    if (!url) return nil;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    if ([asset tracksWithMediaType:AVMediaTypeAudio].count == 0) {
        WNCLogAlways(@"⚠️ prepare: source has no audio track");
        return url;
    }
    NSString *preset = gVideo4K
        ? AVAssetExportPresetHighestQuality
        : AVAssetExportPreset1920x1080;
    NSString *outName = [[[url.lastPathComponent stringByDeletingPathExtension]
        stringByAppendingString:@"-wx"] stringByAppendingPathExtension:@"mp4"];
    NSURL *out = [NSURL fileURLWithPath:
        [NSTemporaryDirectory() stringByAppendingPathComponent:outName]];
    [[NSFileManager defaultManager] removeItemAtURL:out error:nil];
    AVAssetExportSession *exporter = [AVAssetExportSession
        exportSessionWithAsset:asset presetName:preset];
    if (!exporter) {
        WNCLogAlways(@"⚠️ prepare: no export session for %@", preset);
        return [self ensureMp4WithAudioForURL:url] ?: url;
    }
    exporter.outputURL = out;
    exporter.outputFileType = AVFileTypeMPEG4;
    exporter.shouldOptimizeForNetworkUse = YES;
    __block BOOL finished = NO;
    dispatch_semaphore_t sema = dispatch_semaphore_create(0);
    [exporter exportAsynchronouslyWithCompletionHandler:^{
        finished = YES;
        dispatch_semaphore_signal(sema);
    }];
    dispatch_semaphore_wait(sema,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60.0 * NSEC_PER_SEC)));
    if (!finished || exporter.status != AVAssetExportSessionStatusCompleted) {
        WNCLogAlways(@"⚠️ prepare failed status=%ld err=%@",
                     (long)exporter.status, exporter.error);
        return [self ensureMp4WithAudioForURL:url] ?: url;
    }
    if (![self urlHasAudioTrack:out]) {
        WNCLogAlways(@"⚠️ prepare: exported file lost audio, keep original");
        return url;
    }
    WNCLogAlways(@"✅ prepared %@ preset=%@ audio=%@ size=%lld",
                 out.lastPathComponent, preset,
                 [self audioTrackDescForURL:out],
                 [[[NSFileManager defaultManager]
                    attributesOfItemAtPath:out.path error:nil] fileSize]);
    return out;
}

// 发送已经准备好的视频（主线程）。delivery 走微信自己的 typed 回调，
// editVideoAttr 传 nil —— 上一版自己拼字典，微信拿着当对象用，点发送直接闪退。
- (void)sendPreparedVideo:(NSURL *)url thumb:(UIImage *)thumb peak:(float)peak {
    if (!url) return;
    WNCLoadPreferences();
    WNCLogAlways(@"send prepared video %@ peak=%.3f audioDoc=%d",
                 url.lastPathComponent, peak, (int)[self urlHasAudioTrack:url]);
    [self cacheDeliveryContext];
    UIImage *useThumb = thumb ?: [self videoThumbIfNeeded:YES url:url];
    BOOL queued = [self deliverViaSightDelegateIsVideo:YES image:nil data:nil
                                                   url:url thumb:useThumb];
    WNCLogAlways(@"prepared send queued=%d", queued);
    if (!queued) {
        [self dismissViewControllerAnimated:NO completion:^{
            [self dismissInterceptedPageWithCompletion:^{
                BOOL ok = [self pasteIntoChatIsVideo:YES image:nil url:url];
                WNCLogAlways(@"fallback paste ok=%d", ok);
                if (!ok) [self showDoneAlertOn:[self chatHost] isVideo:YES];
            }];
        }];
        return;
    }
    [self finishSightFlowAfterDelivery];
}

// 微信收下媒体之后的统一收尾：按微信自己的出口收页，最后停在聊天。
- (void)finishSightFlowAfterDelivery {
    id delegate = nil;
    @try { delegate = [self.interceptedPage valueForKey:@"delegate"]; }
    @catch (__unused NSException *exception) {}
    BOOL ended = NO;
    NSArray<NSString *> *endSelectors = @[
        @"dismissImagePickerForPicker:",
        @"dismissImagePicker",
        @"p_dismissPickerForInstantSendIfNeeded:",
        @"p_dismissPicker:",
    ];
    for (NSString *name in endSelectors) {
        SEL selector = NSSelectorFromString(name);
        if (!delegate || ![delegate respondsToSelector:selector]) continue;
        BOOL takesArg = [name rangeOfString:@":"].location != NSNotFound;
        @try {
            if (takesArg) {
                ((void (*)(id, SEL, id))objc_msgSend)(delegate, selector,
                                                      self.interceptedPage);
            } else {
                ((void (*)(id, SEL))objc_msgSend)(delegate, selector);
            }
            WNCLogAlways(@"end sight flow via %@", name);
            ended = YES;
            break;
        } @catch (NSException *exception) {
            WNCLogAlways(@"%@ threw %@: %@", name, exception.name, exception.reason);
        }
    }
    gSuppressInterceptUntil = CACurrentMediaTime() + 0.8;
    [self dismissViewControllerAnimated:NO completion:^{
        // 微信自己收尾后如果又把取景页顶了回来（抑制期内会静默隐藏），
        // 这里再补两次无动画收页，确保最后停在聊天。
        NSInteger passes = ended ? 2 : 1;
        for (NSInteger i = 0; i < passes; i++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)((0.5 + 0.8 * i) * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [self dismissWeChatCameraPageAndSend];
            });
        }
    }];
}

- (void)sendPendingMediaIsVideo:(BOOL)isVideo
                          image:(UIImage *)image
                           data:(NSData *)data
                            url:(NSURL *)url {
    // 视频一律走 prepareVideoForDelivery: + sendPreparedVideo:（后台导出、
    // 主线程只做投递）。这里只处理照片；万一被其它路径叫到视频，退回
    // 原文件直接投递，绝不在主线程上跑导出。
    if (isVideo && url) {
        [self sendPreparedVideo:url thumb:[self videoThumbIfNeeded:YES url:url]
                           peak:-1.0f];
        return;
    }
    [self cacheDeliveryContext];
    BOOL queued = [self deliverViaSightDelegateIsVideo:NO image:image
                                                   data:data url:nil thumb:nil];
    [self teardownCapture];   // 照片已经交出去了，相机和麦克风立刻交还
    WNCLogAlways(@"review send queued=%d isVideo=%d", queued, isVideo);
    if (!queued) {
        // 微信没收：先收我们自己这页，再用微信自己的出口收掉它的相机页，
        // 然后粘贴进输入框（手动 dismiss 微信相机页会闪退，别用）。
        [self dismissViewControllerAnimated:NO completion:^{
            [self dismissWeChatCameraPageAndSend];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(0.8 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                BOOL ok = [self pasteIntoChatIsVideo:NO image:image url:nil];
                WNCLogAlways(@"fallback paste ok=%d", ok);
                if (!ok) [self showDoneAlertOn:[self chatHost] isVideo:NO];
            });
        }];
        return;
    }
    [self finishSightFlowAfterDelivery];
}


- (UIButton *)findConfirmButtonInView:(UIView *)view {
    if ([view isKindOfClass:[UIButton class]]) {
        UIButton *button = (UIButton *)view;
        NSArray<NSString *> *titles = @[@"发送", @"完成", @"使用", @"确定", @"发表"];
        NSString *title = [button titleForState:UIControlStateNormal]
            ?: button.titleLabel.text;
        NSString *label = button.accessibilityLabel;
        for (NSString *candidate in titles) {
            if ([title isEqualToString:candidate] ||
                [label isEqualToString:candidate]) {
                if (button.enabled && !button.hidden && button.alpha > 0.01 &&
                    !CGRectIsEmpty(button.frame)) {
                    return button;
                }
            }
        }
    }
    for (UIView *subview in view.subviews) {
        UIButton *found = [self findConfirmButtonInView:subview];
        if (found) return found;
    }
    return nil;
}

- (void)fallbackPasteSendIsVideo:(BOOL)isVideo
                           image:(UIImage *)image
                             url:(NSURL *)url {
    [self dismissInterceptedPageWithCompletion:^{
        BOOL ok = [self pasteIntoChatIsVideo:isVideo image:image url:url];
        WNCLogAlways(@"fallback paste ok=%d", ok);
        if (!ok) {
            [self showDoneAlertOn:[self chatHost] isVideo:isVideo];
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            BOOL pressed = [self pressSendInChatHost];
            WNCLogAlways(@"fallback send pressed=%d", pressed);
        });
    }];
}

- (void)dismissWeChatCameraPageAndSend {
    UIViewController *page = self.interceptedPage;
    if (!page) {
        WNCLogAlways(@"no camera page to dismiss");
        return;
    }
    if (page.isBeingDismissed || !page.view.window) {
        WNCLogAlways(@"camera page already dismissed, skip");
        return;
    }
    WNCLogAlways(@"dismissing WeChat camera page to send");
    SEL dismissSelf = NSSelectorFromString(@"dismissMyselfAnimated:");
    if ([page respondsToSelector:dismissSelf]) {
        @try {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(page, dismissSelf, YES);
            return;
        } @catch (NSException *exception) {
            WNCLogAlways(@"dismissMyselfAnimated threw %@", exception.reason);
        }
    }
    UIViewController *presenting = page.presentingViewController;
    if (presenting) {
        [presenting dismissViewControllerAnimated:YES completion:nil];
        return;
    }
    UINavigationController *nav = page.navigationController;
    if (nav) [nav popViewControllerAnimated:YES];
}

// 在聊天页里找那个「发送」按钮并点它。
- (BOOL)pressSendInChatHost {
    UIViewController *host = [self chatHost];
    UIButton *button = [self findSendButtonInView:host.view];
    if (!button) return NO;
    WNCLogAlways(@"tapping send button %@", NSStringFromClass([button class]));
    [button sendActionsForControlEvents:UIControlEventTouchUpInside];
    return YES;
}

- (UIButton *)findSendButtonInView:(UIView *)view {
    if ([view isKindOfClass:[UIButton class]]) {
        UIButton *button = (UIButton *)view;
        NSString *title = [button titleForState:UIControlStateNormal] ?: button.titleLabel.text;
        NSString *label = button.accessibilityLabel;
        if ([title isEqualToString:@"发送"] || [label isEqualToString:@"发送"]) {
            return button;
        }
    }
    NSString *label = view.accessibilityLabel;
    if ([label isEqualToString:@"发送"] && [view isKindOfClass:[UIControl class]]) {
        return (UIButton *)view;
    }
    for (UIView *subview in view.subviews) {
        UIButton *found = [self findSendButtonInView:subview];
        if (found) return found;
    }
    return nil;
}

- (void)finishWithVideoURL:(NSURL *)url {
    [self cacheDeliveryContext];
    UIImage *thumb = [self thumbnailForVideoURL:url];
    if (gTryAutoSend &&
        [self deliverMediaIsVideo:YES image:thumb data:nil url:url]) {
        [self closeAfterDelivery];
        return;
    }
    [self showVideoNotSentAlertForURL:url];
}

- (void)showVideoNotSentAlertForURL:(NSURL *)url {
    NSString *message = @"微信这个版本没接下这段视频。点「回聊天」后再试一次拍摄。";
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"视频已录好"
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"回聊天"
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *a) {
        [weakSelf closeToChat];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"留在这里继续拍"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)closeToChat {
    [self teardownCapture];
    if (self.interceptedPage && self.interceptedPage.presentingViewController) {
        [self dismissViewControllerAnimated:YES completion:^{
            [self dismissInterceptedPageWithCompletion:nil];
        }];
        return;
    }
    UIViewController *page = self.interceptedPage;
    [self dismissViewControllerAnimated:YES completion:^{
        if (page && page.view.alpha < 1.0) page.view.alpha = 1.0;
    }];
}

- (void)closeAfterDelivery {
    [self teardownCapture];
    UIViewController *page = self.interceptedPage;
    [self dismissViewControllerAnimated:YES completion:^{
        if (page && page.view.alpha < 1.0) page.view.alpha = 1.0;
    }];
}

- (void)showDoneAlertOn:(UIViewController *)host isVideo:(BOOL)isVideo {
    while (host.presentedViewController) host = host.presentedViewController;
    if (!host) return;
    NSString *message;
    if (isVideo) {
        message = @"没能直接发进聊天，再拍一次试试。";
    } else {
        message = @"没能直接发进聊天，照片已复制，可长按输入框粘贴发送。";
    }
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:(isVideo ? @"已录好" : @"已拍好")
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                              style:UIAlertActionStyleDefault
                                            handler:nil]];
    [host presentViewController:alert animated:YES completion:nil];
}

- (void)showFailureAlert:(NSString *)message {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"出错了"
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                              style:UIAlertActionStyleDefault
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

#pragma mark - Presenting

static UIViewController *WNCVisiblePresenter(UIViewController *candidate) {
    // presenter 必须真的挂在某个 window 上，否则 present 出来是纯黑一片。
    UIViewController *vc = candidate;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if (vc.view.window) return vc;
    UIWindow *key = nil;
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.isKeyWindow) { key = w; break; }
    }
    if (!key) {
        for (UIWindow *w in UIApplication.sharedApplication.windows) {
            if (!w.hidden && w.windowLevel <= UIWindowLevelNormal + 1) { key = w; break; }
        }
    }
    UIViewController *root = key.rootViewController;
    while (root.presentedViewController) root = root.presentedViewController;
    if (root && root.view.window) {
        WNCLogAlways(@"presenter %@ not on screen, fallback to %@",
                     NSStringFromClass([candidate class]),
                     NSStringFromClass([root class]));
        return root;
    }
    return vc;
}

static void WNCPresentNativeCamera(UIViewController *presenter,
                                   UIViewController *interceptedPage,
                                   void (^completion)(void)) {
    if (gDebugLog) WNCDumpCameraPageOnce(interceptedPage);
    presenter = WNCVisiblePresenter(presenter);
    WNCCameraViewController *camera = [[WNCCameraViewController alloc] init];
    camera.presenter = presenter;
    camera.interceptedPage = interceptedPage;
    camera.modalPresentationStyle = UIModalPresentationFullScreen;
    gPresentingOurCamera = YES;
    [presenter presentViewController:camera animated:YES completion:^{
        gPresentingOurCamera = NO;
        if (completion) completion();
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        gPresentingOurCamera = NO;
    });
}

#pragma mark - Hooks

static char kWNCHandledPageKey;
static char kWNCNativeSwitchKey;

// 用户切到微信自带相机后，那边没有我们的按钮，就回不来了。
// 在微信相机页左上角挂一个「原生相机」胶囊，点它重新接管。
@interface WNCNativeSwitchHandler : NSObject
@property (nonatomic, weak) UIViewController *page;
@end

@implementation WNCNativeSwitchHandler
- (void)tapped:(UIButton *)sender {
    UIViewController *page = self.page;
    if (!page) return;
    WNCLogAlways(@"switch back to native camera tapped on %@",
                 NSStringFromClass([page class]));
    gUseWeChatCamera = NO;
    CFPreferencesSetAppValue((__bridge CFStringRef)@"useWeChatCamera",
                             (__bridge CFPropertyListRef)@NO,
                             (__bridge CFStringRef)kWNCDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kWNCDomain);
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)kWNCPreferencesNotification, NULL, NULL, true);
    page.view.alpha = 0;
    WNCPresentNativeCamera(page, page, ^{
        if (!page.presentedViewController) {
            page.view.alpha = 1;
            WNCLogAlways(@"native camera present failed, WeChat camera restored");
        }
    });
}
@end

static void WNCInstallNativeSwitch(UIViewController *page) {
    if (objc_getAssociatedObject(page, &kWNCNativeSwitchKey)) return;
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    [button setTitle:@"原生相机" forState:UIControlStateNormal];
    button.titleLabel.font =
        [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    button.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    button.layer.cornerRadius = 15;
    // 往下挪一档：贴着微信相机顶部那一排（相册缩略图/关闭）下面，
    // 原来贴安全区太近，会和顶部控件打架。
    CGFloat top = page.view.safeAreaInsets.top + 64;
    button.frame = CGRectMake(16, top, 76, 30);
    WNCNativeSwitchHandler *handler = [[WNCNativeSwitchHandler alloc] init];
    handler.page = page;
    [button addTarget:handler action:@selector(tapped:)
      forControlEvents:UIControlEventTouchUpInside];
    [page.view addSubview:button];
    objc_setAssociatedObject(page, &kWNCNativeSwitchKey, button,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // handler 要跟着页面活，否则 target 会被释放导致按钮点不动
    objc_setAssociatedObject(button, &kWNCNativeSwitchKey, handler,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    WNCLogAlways(@"native camera switch installed on %@",
                 NSStringFromClass([page class]));
}

%hook UIViewController

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    if (WNCShouldReplace(self) &&
        !objc_getAssociatedObject(self, &kWNCHandledPageKey)) {
        // Hide WeChat's camera UI for the brief moment before ours
        // covers it; restored in viewDidAppear if presenting fails.
        self.view.alpha = 0;
    }
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    // 用户把开关切到微信自带相机后，在他自己的相机页上挂一个「原生相机」，
    // 否则一旦切过去就再也回不到我们这套界面。
    if (gEnabled && gReplaceCamera && gUseWeChatCamera &&
        WNCIsWeChatCameraPage(self) &&
        !objc_getAssociatedObject(self, &kWNCHandledPageKey)) {
        WNCInstallNativeSwitch(self);
    }
    if (!WNCShouldReplace(self)) return;
    if (objc_getAssociatedObject(self, &kWNCHandledPageKey)) return;
    objc_setAssociatedObject(self, &kWNCHandledPageKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (CACurrentMediaTime() < gSuppressInterceptUntil) {
        WNCLogAlways(@"camera page appeared %@ but suppressed (sending in progress)",
                     NSStringFromClass([self class]));
        // 发送过程中微信又把拍照页顶上来：直接藏起来并收掉，不能让用户看到
        // 它闪一下。这里不弹我们自己的相机。
        self.view.alpha = 0;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIViewController *presenting = self.presentingViewController;
            if (presenting) {
                [presenting dismissViewControllerAnimated:NO completion:nil];
            } else if (self.navigationController &&
                       self.navigationController.topViewController == self) {
                [self.navigationController popViewControllerAnimated:NO];
            }
        });
        return;
    }
    WNCLogAlways(@"camera page appeared %@, replacing from page itself",
                 NSStringFromClass([self class]));
    WNCPresentNativeCamera(self, self, ^{
        if (!self.presentedViewController) {
            self.view.alpha = 1;
            WNCLogAlways(@"presenting native camera failed, WeChat camera restored");
        }
    });
}

- (void)presentViewController:(UIViewController *)viewControllerToPresent
                     animated:(BOOL)flag
                   completion:(void (^)(void))completion {
    if (gDebugLog) {
        WNCLog(@"present %@", NSStringFromClass([viewControllerToPresent class]));
    }
    if ([viewControllerToPresent isKindOfClass:[UIImagePickerController class]]) {
        UIImagePickerController *picker =
            (UIImagePickerController *)viewControllerToPresent;
        if (picker.sourceType == UIImagePickerControllerSourceTypeCamera) {
            picker.allowsEditing = NO;
        }
        %orig;
        return;
    }
    if (WNCShouldReplace(viewControllerToPresent)) {
        WNCLogAlways(@"replacing WeChat camera page %@ with native-style camera",
               NSStringFromClass([viewControllerToPresent class]));
        WNCPresentNativeCamera(self, viewControllerToPresent, completion);
        return;
    }
    %orig;
}

%end

%hook UINavigationController

- (void)pushViewController:(UIViewController *)viewController animated:(BOOL)animated {
    if (gDebugLog) {
        WNCLog(@"push %@", NSStringFromClass([viewController class]));
    }
    // 不再在 push 里直接弹我们相机：被 push 的页面此时还没进视图层级，
    // 从 topViewController 里 present 会拿到一个不在 window 上的宿主，
    // 真机表现就是进来一片黑。这里照常 push（viewWillAppear 会先把
    // 微信相机页 alpha 藏掉），再统一由 viewDidAppear 替换。
    if (gDebugLog && WNCShouldReplace(viewController)) {
        WNCLogAlways(@"pushed WeChat camera page %@, will replace on appear",
               NSStringFromClass([viewController class]));
    }
    %orig;
}

%end

#pragma mark - Original quality (no JPEG re-compression inside WeChat)

%hookf(NSData *, UIImageJPEGRepresentation, UIImage *image, CGFloat compressionQuality) {
    if (gEnabled && gForceOriginalQuality && compressionQuality < 1.0) {
        compressionQuality = 1.0;
    }
    return %orig(image, compressionQuality);
}

static BOOL WNCDestinationSupportsQuality(CGImageDestinationRef destination) {
    // 只有 JPEG 这类支持有损质量参数的容器才加键；PNG / GIF 等加了会抛
    // NSInvalidArgumentException，微信在发视频缩略图时正好走这条路径，
    // 真机表现就是「选视频发送直接闪退」。
    @try {
        // 这套 SDK 头文件里没有这个符号，运行时按名字取，取不到就当作不支持。
        static CFStringRef (*getType)(CGImageDestinationRef) = NULL;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            getType = (CFStringRef (*)(CGImageDestinationRef))
                dlsym((void *)-2L /* RTLD_DEFAULT */, "CGImageDestinationGetType");
        });
        if (!getType) return NO;
        CFStringRef type = getType(destination);
        if (type == NULL) return NO;
        NSString *t = (__bridge NSString *)type;
        return [t isEqualToString:@"public.jpeg"] ||
               [t isEqualToString:@"public.heic"] ||
               [t isEqualToString:@"public.heif"];
    } @catch (__unused NSException *e) {
        return NO;
    }
}

%hookf(void, CGImageDestinationAddImage, CGImageDestinationRef destination,
       CGImageRef image, CFDictionaryRef properties) {
    if (gEnabled && gForceOriginalQuality && image &&
        WNCDestinationSupportsQuality(destination)) {
        @try {
            NSMutableDictionary *props = properties
                ? [(__bridge NSDictionary *)properties mutableCopy]
                : [NSMutableDictionary dictionary];
            props[(NSString *)kCGImageDestinationLossyCompressionQuality] = @1.0;
            %orig(destination, image, (__bridge CFDictionaryRef)props);
            return;
        } @catch (__unused NSException *e) {
            // 落到下面走原始属性，宁可不压也别崩
        }
    }
    %orig(destination, image, properties);
}

%ctor {
    NSString *bundleID = [NSBundle mainBundle].bundleIdentifier;
    if (![bundleID isEqualToString:@"com.tencent.xin"]) return;
    WNCLoadPreferences();
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), NULL,
        WNCPreferencesChanged,
        (__bridge CFStringRef)kWNCPreferencesNotification,
        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    Method startRunning = class_getInstanceMethod(
        [AVCaptureSession class], NSSelectorFromString(@"startRunning"));
    if (startRunning) {
        gOrigStartRunning = (void (*)(id, SEL))method_getImplementation(startRunning);
        method_setImplementation(startRunning, (IMP)WNCBlockedStartRunning);
    }
    %init;
    WNCLog(@"loaded in WeChat, enabled=%d replace=%d forceOriginal=%d",
           gEnabled, gReplaceCamera, gForceOriginalQuality);
}
