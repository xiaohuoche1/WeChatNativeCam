#import "WeChatNativeCamPrefsController.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

@implementation WeChatNativeCamPrefsController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

#pragma mark - 赞助

// 安装包里带的一份收款码，优先用 bundle 自己的资源查找，找不到再按
// 无根 / 隐根两个安装前缀的绝对路径兜底。
- (UIImage *)sponsorQRImage {
    NSBundle *bundle = [NSBundle bundleForClass:[self class]];
    NSString *path = [bundle pathForResource:@"SponsorQR" ofType:@"png"];
    if (!path) {
        NSArray<NSString *> *fallbacks = @[
            @"/var/jb/Library/PreferenceBundles/WeChatNativeCamPrefs.bundle/SponsorQR.png",
            @"/Library/PreferenceBundles/WeChatNativeCamPrefs.bundle/SponsorQR.png"
        ];
        for (NSString *candidate in fallbacks) {
            if ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) {
                path = candidate;
                break;
            }
        }
    }
    if (!path) return nil;
    return [UIImage imageWithContentsOfFile:path];
}

- (void)showSponsor:(PSSpecifier *)specifier {
    UIImage *qrImage = [self sponsorQRImage];
    if (!qrImage) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"没有找到收款码"
            message:@"安装包里的 SponsorQR.png 缺失，重装一次插件再试。"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
                                                  style:UIAlertActionStyleCancel
                                                handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    UIViewController *vc = [[UIViewController alloc] init];
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    vc.view.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];

    UIControl *backdrop = [[UIControl alloc] initWithFrame:vc.view.bounds];
    backdrop.backgroundColor = [UIColor clearColor];
    [backdrop addTarget:self action:@selector(closeSponsorPanel)
        forControlEvents:UIControlEventTouchUpInside];
    [vc.view addSubview:backdrop];

    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [UIColor secondarySystemBackgroundColor];
    card.layer.cornerRadius = 16.0;
    card.layer.masksToBounds = YES;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [vc.view addSubview:card];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"赞助一下（喝杯饮料）";
    title.font = [UIFont boldSystemFontOfSize:17];
    title.textAlignment = NSTextAlignmentCenter;
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:title];

    UIImageView *qr = [[UIImageView alloc] initWithImage:qrImage];
    qr.contentMode = UIViewContentModeScaleAspectFit;
    qr.layer.cornerRadius = 8.0;
    qr.layer.masksToBounds = YES;
    qr.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:qr];

    UILabel *hint = [[UILabel alloc] init];
    hint.text = @"微信扫一扫上面的二维码即可赞助，也可以截图后从相册选图付款";
    hint.font = [UIFont systemFontOfSize:13];
    hint.textColor = [UIColor secondaryLabelColor];
    hint.textAlignment = NSTextAlignmentCenter;
    hint.numberOfLines = 0;
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:hint];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:15];
    [close addTarget:self action:@selector(closeSponsorPanel)
    forControlEvents:UIControlEventTouchUpInside];
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:close];

    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:vc.view.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:vc.view.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:300.0],

        [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:16.0],
        [title.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [title.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],

        [qr.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:12.0],
        [qr.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [qr.widthAnchor constraintEqualToConstant:200.0],
        [qr.heightAnchor constraintEqualToConstant:272.0],

        [hint.topAnchor constraintEqualToAnchor:qr.bottomAnchor constant:10.0],
        [hint.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20.0],
        [hint.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20.0],

        [close.topAnchor constraintEqualToAnchor:hint.bottomAnchor constant:6.0],
        [close.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [close.heightAnchor constraintEqualToConstant:40.0],
        [close.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10.0],
    ]];

    [self presentViewController:vc animated:YES completion:nil];
}

- (void)closeSponsorPanel {
    [self dismissViewControllerAnimated:YES completion:nil];
}

#pragma mark - QQ 群

// 优先群名片深链，微信/QQ 没装或打不开就退回网页版群入口。
- (void)joinQQGroup:(PSSpecifier *)specifier {
    NSURL *qq = [NSURL URLWithString:@"mqqapi://card/show_pslcard?src_type=internal"
                                      @"&version=1&uin=934601686&card_type=group&source=qrcode"];
    if (!qq) return;
    [[UIApplication sharedApplication] openURL:qq options:@{} completionHandler:^(BOOL ok) {
        if (ok) return;
        NSURL *web = [NSURL URLWithString:
            @"https://qm.qq.com/cgi-bin/qm/qr?k=&groupnumber=934601686"];
        if (web) {
            [[UIApplication sharedApplication] openURL:web options:@{} completionHandler:nil];
        }
    }];
}

#pragma mark - 插件源

- (void)openRepo:(PSSpecifier *)specifier {
    // 优先直接拉起 Sileo 并定位到这个源；Sileo 的 source 链接格式是
    // sileo://source/<源地址>。没装 Sileo 时再退回网页。
    NSString *repo = @"https://xiaohuoche1.github.io/jibo-repo/";
    NSURL *sileo = [NSURL URLWithString:
        [@"sileo://source/" stringByAppendingString:repo]];
    if (sileo) {
        [[UIApplication sharedApplication] openURL:sileo
                                             options:@{}
                                   completionHandler:^(BOOL success) {
            if (success) return;
            NSURL *web = [NSURL URLWithString:repo];
            if (web) {
                [[UIApplication sharedApplication] openURL:web
                                                     options:@{}
                                           completionHandler:nil];
            }
        }];
        return;
    }
    NSURL *web = [NSURL URLWithString:repo];
    if (web) {
        [[UIApplication sharedApplication] openURL:web
                                             options:@{}
                                   completionHandler:nil];
    }
}

@end
