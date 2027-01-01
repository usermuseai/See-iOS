#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>

// See plugin injected into the official Weibo app.
// Floating "See" button -> paste a Weibo post link -> saves its Live
// Photos (paired, with sound) / images to Photos, using the host app's
// own logged-in cookies. No credentials are embedded or extracted.

static UIWindow *SPWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) {
            for (UIWindow *w in ((UIWindowScene *)scene).windows)
                if (w.isKeyWindow) return w;
        }
    }
    return UIApplication.sharedApplication.windows.firstObject;
}
static UIViewController *SPRootVC(void) {
    UIViewController *vc = SPWindow().rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}
static void SPToast(NSString *msg) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"See"
            message:msg preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [SPRootVC() presentViewController:a animated:YES completion:nil];
    });
}
static NSString *SPNormalizeLive(NSString *raw) {
    NSString *v = [[raw stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"]
                   stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([v hasPrefix:@"//"]) v = [@"https:" stringByAppendingString:v];
    if ([v hasPrefix:@"http://"]) v = [@"https://" stringByAppendingString:[v substringFromIndex:7]];
    if ([v containsString:@"video.weibo.com"] && [v containsString:@"livephoto="]) return v;
    if ([v containsString:@"livephoto"] && [v.lowercaseString containsString:@".mov"] &&
        ![v containsString:@"Expires"] && ![v containsString:@"ssig"]) {
        NSString *enc = [v stringByAddingPercentEncodingWithAllowedCharacters:
            [NSCharacterSet alphanumericCharacterSet]];
        // alphanumeric set drops -._~ escapes are harmless for the wrapper
        return [@"https://video.weibo.com/media/play?livephoto=" stringByAppendingString:enc];
    }
    return v;
}
static void SPCollect(id obj, NSMutableArray<NSString *> *images,
                      NSMutableArray<NSString *> *lives) {
    if ([obj isKindOfClass:NSString.class]) {
        NSString *s = obj; NSString *l = s.lowercaseString;
        if (![l hasPrefix:@"http"]) return;
        if ([l containsString:@".mov"] || [l containsString:@"livephoto="] ||
            ([l containsString:@".mp4"] && [l containsString:@"video"]))
            [lives addObject:SPNormalizeLive(s)];
        else if ([l containsString:@"sinaimg"] &&
                 ([l containsString:@".jpg"] || [l containsString:@".jpeg"] ||
                  [l containsString:@"/large/"] || [l containsString:@"/mw2000/"] ||
                  [l containsString:@"/osj1080/"]))
            [images addObject:s];
    } else if ([obj isKindOfClass:NSArray.class]) {
        for (id v in obj) SPCollect(v, images, lives);
    } else if ([obj isKindOfClass:NSDictionary.class]) {
        for (id v in ((NSDictionary *)obj).allValues) SPCollect(v, images, lives);
    }
}
static NSURLRequest *SPRequest(NSString *url) {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    [r setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        forHTTPHeaderField:@"User-Agent"];
    [r setValue:@"https://m.weibo.cn/" forHTTPHeaderField:@"Referer"];
    r.timeoutInterval = 30;
    return r;
}
static void SPDownload(NSString *url, NSString *ext,
                       void (^done)(NSURL *file)) {
    [[NSURLSession.sharedSession downloadTaskWithRequest:SPRequest(url)
        completionHandler:^(NSURL *tmp, NSURLResponse *resp, NSError *err) {
        NSInteger code = [(NSHTTPURLResponse *)resp statusCode];
        if (!tmp || err || code < 200 || code > 299) { done(nil); return; }
        NSData *head = [NSFileHandle fileHandleForReadingFromURL:tmp error:nil]
            ? [[NSFileHandle fileHandleForReadingFromURL:tmp error:nil] readDataOfLength:12] : nil;
        if ([ext isEqualToString:@"mov"] || [ext isEqualToString:@"mp4"]) {
            NSString *box = head.length >= 8
                ? [[NSString alloc] initWithData:[head subdataWithRange:NSMakeRange(4,4)]
                                        encoding:NSASCIIStringEncoding] : @"";
            if (![box isEqualToString:@"ftyp"]) { done(nil); return; }
        }
        NSURL *dest = [NSURL fileURLWithPath:[NSTemporaryDirectory()
            stringByAppendingPathComponent:[NSUUID.UUID.UUIDString
                stringByAppendingPathExtension:ext]]];
        [NSFileManager.defaultManager moveItemAtURL:tmp toURL:dest error:nil];
        done(dest);
    }] resume];
}
static NSString *SPLiveIdentifier(NSURL *videoFile) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:videoFile options:nil];
    NSMutableArray *items = [NSMutableArray arrayWithArray:asset.metadata ?: @[]];
    for (NSString *format in asset.availableMetadataFormats)
        [items addObjectsFromArray:[asset metadataForFormat:format] ?: @[]];
    for (AVMetadataItem *item in items)
        if ([item.identifier containsString:@"content.identifier"] && item.stringValue.length)
            return item.stringValue;
    return nil;
}
static NSURL *SPImageWithIdentifier(NSURL *imageFile, NSString *identifier) {
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)imageFile, NULL);
    if (!src) return imageFile;
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    NSDictionary *props = (__bridge_transfer NSDictionary *)
        CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
    NSMutableDictionary *all = [props mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *maker = [all[(__bridge NSString *)kCGImagePropertyMakerAppleDictionary]
                                  mutableCopy] ?: [NSMutableDictionary dictionary];
    maker[@"17"] = identifier;
    all[(__bridge NSString *)kCGImagePropertyMakerAppleDictionary] = maker;
    NSURL *dest = [NSURL fileURLWithPath:[NSTemporaryDirectory()
        stringByAppendingPathComponent:[NSUUID.UUID.UUIDString
            stringByAppendingPathExtension:@"jpg"]]];
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)dest, CFSTR("public.jpeg"), 1, NULL);
    if (!img || !dst) { if (src) CFRelease(src); return imageFile; }
    CGImageDestinationAddImage(dst, img, (__bridge CFDictionaryRef)all);
    BOOL ok = CGImageDestinationFinalize(dst);
    CFRelease(dst); CGImageRelease(img); CFRelease(src);
    return ok ? dest : imageFile;
}
static void SPSavePair(NSURL *imageFile, NSURL *videoFile, void (^done)(BOOL)) {
    NSString *identifier = SPLiveIdentifier(videoFile);
    NSURL *paired = identifier ? SPImageWithIdentifier(imageFile, identifier) : imageFile;
    [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
        PHAssetCreationRequest *req = [PHAssetCreationRequest creationRequestForAsset];
        [req addResourceWithType:PHAssetResourceTypePhoto fileURL:paired options:nil];
        [req addResourceWithType:PHAssetResourceTypePairedVideo fileURL:videoFile options:nil];
    } completionHandler:^(BOOL ok, NSError *e) { done(ok); }];
}
static void SPSaveStatus(NSString *input) {
    NSRegularExpression *re = [NSRegularExpression
        regularExpressionWithPattern:@"(\\d{10,})" options:0 error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:input options:0
        range:NSMakeRange(0, input.length)];
    if (!m) { SPToast(@"没识别到微博 ID，把微博链接整条粘进来"); return; }
    NSString *mid = [input substringWithRange:[m rangeAtIndex:1]];
    NSString *url = [@"https://m.weibo.cn/statuses/show?id=" stringByAppendingString:mid];
    [[NSURLSession.sharedSession dataTaskWithRequest:SPRequest(url)
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        id obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (!obj) { SPToast(@"这条微博接口没返回，确认链接和登录状态"); return; }
        NSMutableArray *images = [NSMutableArray array];
        NSMutableArray *lives = [NSMutableArray array];
        SPCollect(obj, images, lives);
        // derived paired MOV from each still's pid
        for (NSString *img in [images copy]) {
            NSString *pid = img.lastPathComponent.stringByDeletingPathExtension;
            if (pid.length >= 10)
                [lives insertObject:SPNormalizeLive([NSString stringWithFormat:
                    @"https://livephoto.us.sinaimg.cn/%@.mov", pid]) atIndex:0];
        }
        if (!images.count) { SPToast(@"没找到图片"); return; }
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly
            handler:^(PHAuthorizationStatus st) {
            if (st != PHAuthorizationStatusAuthorized &&
                st != PHAuthorizationStatusLimited) {
                SPToast(@"没有相册添加权限"); return;
            }
            __block NSInteger savedLive = 0, savedImage = 0, pending = images.count;
            for (NSString *img in images) {
                SPDownload(img, @"jpg", ^(NSURL *imageFile) {
                    if (!imageFile) { if (--pending == 0)
                        SPToast([NSString stringWithFormat:@"完成：Live 图 %ld 张，图片 %ld 张",
                                 (long)savedLive, (long)savedImage]); return; }
                    if (!lives.count) {
                        [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
                            [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:imageFile];
                        } completionHandler:^(BOOL ok, NSError *e) {
                            if (ok) savedImage++;
                            if (--pending == 0)
                                SPToast([NSString stringWithFormat:@"完成：Live 图 %ld 张，图片 %ld 张",
                                         (long)savedLive, (long)savedImage]);
                        }];
                        return;
                    }
                    __block NSInteger idx = 0;
                    __block void (^tryNext)(void);
                    tryNext = ^{
                        if (idx >= (NSInteger)lives.count) {
                            [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
                                [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:imageFile];
                            } completionHandler:^(BOOL ok, NSError *e) {
                                if (ok) savedImage++;
                                if (--pending == 0)
                                    SPToast([NSString stringWithFormat:@"完成：Live 图 %ld 张，图片 %ld 张",
                                             (long)savedLive, (long)savedImage]);
                            }];
                            return;
                        }
                        SPDownload(lives[idx++], @"mov", ^(NSURL *videoFile) {
                            if (!videoFile) { tryNext(); return; }
                            SPSavePair(imageFile, videoFile, ^(BOOL ok) {
                                if (ok) { savedLive++;
                                    if (--pending == 0)
                                        SPToast([NSString stringWithFormat:@"完成：Live 图 %ld 张，图片 %ld 张",
                                                 (long)savedLive, (long)savedImage]);
                                } else tryNext();
                            });
                        });
                    };
                    tryNext();
                });
            }
        }];
    }] resume];
}

@interface SeePlugin : NSObject
@end
@implementation SeePlugin
+ (void)load {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [self installButton]; });
}
+ (void)installButton {
    UIWindow *w = SPWindow();
    if (!w) { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
        dispatch_get_main_queue(), ^{ [self installButton]; }); return; }
    if ([w viewWithTag:0x5EE1]) return;
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.tag = 0x5EE1;
    b.frame = CGRectMake(w.bounds.size.width - 64, w.bounds.size.height * 0.62, 52, 52);
    b.backgroundColor = [UIColor colorWithRed:0.1 green:0.45 blue:0.95 alpha:0.92];
    b.layer.cornerRadius = 26;
    [b setTitle:@"See" forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:15];
    [b addTarget:self action:@selector(openPanel) forControlEvents:UIControlEventTouchUpInside];
    [w addSubview:b];
}
+ (void)openPanel {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"See 插件"
        message:@"粘贴微博链接，保存其中的 Live 图（带声音）和图片"
        preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"微博链接或 ID";
        tf.text = UIPasteboard.generalPasteboard.string ?: @"";
    }];
    [a addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *act) { SPSaveStatus(a.textFields.firstObject.text ?: @""); }]];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [SPRootVC() presentViewController:a animated:YES completion:nil];
}
@end
