#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>

// See plugin v2, injected into the official Weibo app.
// While viewing an image full-screen, a "下载" button appears below the
// image. Tapping it saves the image currently on screen; if it is a Live
// Photo, it saves one paired Live Photo with sound. No paste-link panel,
// no embedded credentials: it reuses image URLs the host app itself loads.

@interface SeePlugin : NSObject
+ (void)downloadTapped;
@end

static NSMutableArray<NSDictionary *> *SPRecentURLs; // {url, time}
static UIButton *SPDownloadButton;
static __weak UIImageView *SPCurrentImageView;
static BOOL SPSaving;

static UIWindow *SPWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) {
            for (UIWindow *w in ((UIWindowScene *)scene).windows)
                if (w.isKeyWindow) return w;
        }
    }
    return nil;
}
static UIViewController *SPRootVC(void) {
    UIViewController *vc = SPWindow().rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}
static void SPToast(NSString *msg) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *w = SPWindow(); if (!w) return;
        UILabel *l = [[UILabel alloc] init];
        l.text = msg; l.textColor = UIColor.whiteColor;
        l.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        l.textAlignment = NSTextAlignmentCenter; l.numberOfLines = 2;
        l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.78];
        l.layer.cornerRadius = 10; l.clipsToBounds = YES;
        CGFloat width = MIN(w.bounds.size.width - 48, 340);
        l.frame = CGRectMake((w.bounds.size.width - width) / 2,
                             w.bounds.size.height - w.safeAreaInsets.bottom - 150,
                             width, 44);
        [w addSubview:l];
        [UIView animateWithDuration:0.4 delay:2.2 options:0
                         animations:^{ l.alpha = 0; }
                         completion:^(BOOL f) { [l removeFromSuperview]; }];
    });
}

// ---------- capture image / Live URLs the host app loads ----------
static void SPRecordURL(NSURL *url) {
    if (!url) return;
    NSString *s = url.absoluteString;
    NSString *l = s.lowercaseString;
    if (![l containsString:@"sinaimg"] && ![l containsString:@"livephoto"]) return;
    @synchronized (SPRecentURLs) {
        for (NSInteger i = (NSInteger)SPRecentURLs.count - 1; i >= 0; i--)
            if ([SPRecentURLs[i][@"url"] isEqualToString:s])
                [SPRecentURLs removeObjectAtIndex:i];
        [SPRecentURLs addObject:@{@"url": s,
            @"time": @(NSDate.date.timeIntervalSince1970)}];
        while (SPRecentURLs.count > 80) [SPRecentURLs removeObjectAtIndex:0];
    }
}
static void SPSwizzle(Class cls, SEL orig, SEL swiz) {
    Method o = class_getInstanceMethod(cls, orig);
    Method s = class_getInstanceMethod(cls, swiz);
    if (!o || !s) return;
    if (class_addMethod(cls, orig, method_getImplementation(s),
                        method_getTypeEncoding(s)))
        class_replaceMethod(cls, swiz, method_getImplementation(o),
                            method_getTypeEncoding(o));
    else method_exchangeImplementations(o, s);
}
@interface NSURLSession (SeePlugin)
@end
@implementation NSURLSession (SeePlugin)
- (NSURLSessionDataTask *)sp_dataTaskWithRequest:(NSURLRequest *)r {
    SPRecordURL(r.URL); return [self sp_dataTaskWithRequest:r];
}
- (NSURLSessionDataTask *)sp_dataTaskWithURL:(NSURL *)u {
    SPRecordURL(u); return [self sp_dataTaskWithURL:u];
}
- (NSURLSessionDataTask *)sp_dataTaskWithRequest:(NSURLRequest *)r
    completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))h {
    SPRecordURL(r.URL);
    return [self sp_dataTaskWithRequest:r completionHandler:h];
}
- (NSURLSessionDataTask *)sp_dataTaskWithURL:(NSURL *)u
    completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))h {
    SPRecordURL(u);
    return [self sp_dataTaskWithURL:u completionHandler:h];
}
- (NSURLSessionDownloadTask *)sp_downloadTaskWithRequest:(NSURLRequest *)r {
    SPRecordURL(r.URL); return [self sp_downloadTaskWithRequest:r];
}
- (NSURLSessionDownloadTask *)sp_downloadTaskWithURL:(NSURL *)u {
    SPRecordURL(u); return [self sp_downloadTaskWithURL:u];
}
- (NSURLSessionDownloadTask *)sp_downloadTaskWithRequest:(NSURLRequest *)r
    completionHandler:(void (^)(NSURL *, NSURLResponse *, NSError *))h {
    SPRecordURL(r.URL);
    return [self sp_downloadTaskWithRequest:r completionHandler:h];
}
- (NSURLSessionDownloadTask *)sp_downloadTaskWithURL:(NSURL *)u
    completionHandler:(void (^)(NSURL *, NSURLResponse *, NSError *))h {
    SPRecordURL(u);
    return [self sp_downloadTaskWithURL:u completionHandler:h];
}
@end
@interface UIImageView (SeePlugin)
@end
@implementation UIImageView (SeePlugin)
- (void)sp_sd_setImageWithURL:(NSURL *)u { SPRecordURL(u); [self sp_sd_setImageWithURL:u]; }
- (void)sp_yy_setImageWithURL:(NSURL *)u { SPRecordURL(u); [self sp_yy_setImageWithURL:u]; }
- (void)sp_setImageWithURL:(NSURL *)u { SPRecordURL(u); [self sp_setImageWithURL:u]; }
@end

// ---------- download / Live pairing helpers ----------
static NSString *SPNormalizeLive(NSString *raw) {
    NSString *v = [[raw stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"]
                   stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([v hasPrefix:@"//"]) v = [@"https:" stringByAppendingString:v];
    if ([v hasPrefix:@"http://"]) v = [@"https://" stringByAppendingString:[v substringFromIndex:7]];
    if ([v containsString:@"video.weibo.com"] && [v containsString:@"livephoto="]) return v;
    if ([v containsString:@"livephoto"] && [v.lowercaseString containsString:@".mov"] &&
        ![v containsString:@"Expires"] && ![v containsString:@"ssig"]) {
        NSString *enc = [v stringByAddingPercentEncodingWithAllowedCharacters:
            NSCharacterSet.alphanumericCharacterSet];
        return [@"https://video.weibo.com/media/play?livephoto=" stringByAppendingString:enc];
    }
    return v;
}
static NSURLRequest *SPRequest(NSString *url) {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    [r setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        forHTTPHeaderField:@"User-Agent"];
    [r setValue:@"https://m.weibo.cn/" forHTTPHeaderField:@"Referer"];
    r.timeoutInterval = 30;
    return r;
}
static NSURL *SPDownloadSync(NSString *url, NSString *ext) {
    __block NSURL *result = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession downloadTaskWithRequest:SPRequest(url)
        completionHandler:^(NSURL *tmp, NSURLResponse *resp, NSError *err) {
        NSInteger code = [(NSHTTPURLResponse *)resp statusCode];
        if (tmp && !err && code >= 200 && code <= 299) {
            unsigned long long size = [[NSFileManager.defaultManager
                attributesOfItemAtPath:tmp.path error:nil] fileSize];
            BOOL ok = size > 10000;
            if (ok && ([ext isEqualToString:@"mov"] || [ext isEqualToString:@"mp4"])) {
                NSFileHandle *fh = [NSFileHandle fileHandleForReadingFromURL:tmp error:nil];
                NSData *head = [fh readDataOfLength:12]; [fh closeFile];
                NSString *box = head.length >= 8
                    ? [[NSString alloc] initWithData:[head subdataWithRange:NSMakeRange(4, 4)]
                                            encoding:NSASCIIStringEncoding] : @"";
                ok = [box isEqualToString:@"ftyp"];
            }
            if (ok) {
                NSURL *dest = [NSURL fileURLWithPath:[NSTemporaryDirectory()
                    stringByAppendingPathComponent:[NSUUID.UUID.UUIDString
                        stringByAppendingPathExtension:ext]]];
                if ([NSFileManager.defaultManager moveItemAtURL:tmp toURL:dest error:nil])
                    result = dest;
            }
        }
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 35 * NSEC_PER_SEC));
    return result;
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
    if (!src) return nil;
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
    if (!img || !dst) {
        if (dst) CFRelease(dst); if (img) CGImageRelease(img); CFRelease(src);
        return nil;
    }
    CGImageDestinationAddImage(dst, img, (__bridge CFDictionaryRef)all);
    BOOL ok = CGImageDestinationFinalize(dst);
    CFRelease(dst); CGImageRelease(img); CFRelease(src);
    return ok ? dest : nil;
}
static BOOL SPSavePairSync(NSURL *imageFile, NSURL *videoFile) {
    NSString *identifier = SPLiveIdentifier(videoFile);
    if (!identifier) return NO; // never risk a split image+video save
    NSURL *paired = SPImageWithIdentifier(imageFile, identifier);
    if (!paired) return NO;
    __block BOOL ok = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
        PHAssetCreationRequest *req = [PHAssetCreationRequest creationRequestForAsset];
        [req addResourceWithType:PHAssetResourceTypePhoto fileURL:paired options:nil];
        [req addResourceWithType:PHAssetResourceTypePairedVideo fileURL:videoFile options:nil];
    } completionHandler:^(BOOL success, NSError *e) {
        ok = success; dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
    return ok;
}
static BOOL SPSaveImageSync(NSURL *imageFile) {
    __block BOOL ok = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
        [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:imageFile];
    } completionHandler:^(BOOL success, NSError *e) {
        ok = success; dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
    return ok;
}

// ---------- match on-screen image to a captured original ----------
static NSString *SPPidFromURLString(NSString *s) {
    NSRegularExpression *re = [NSRegularExpression
        regularExpressionWithPattern:@"([0-9A-Za-z]{16,})\\.(?:jpg|jpeg|png|heic|mov|mp4)"
        options:NSRegularExpressionCaseInsensitive error:nil];
    NSArray *matches = [re matchesInString:s options:0 range:NSMakeRange(0, s.length)];
    if (!matches.count) return nil;
    return [s substringWithRange:[matches.lastObject rangeAtIndex:1]];
}
static NSData *SPFingerprint(UIImage *img) {
    if (!img) return nil;
    const int S = 16;
    unsigned char *buf = calloc(S * S, 1);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceGray();
    CGContextRef ctx = CGBitmapContextCreate(buf, S, S, 8, S, cs, kCGImageAlphaNone);
    if (!ctx) { free(buf); CGColorSpaceRelease(cs); return nil; }
    UIGraphicsPushContext(ctx);
    [img drawInRect:CGRectMake(0, 0, S, S)];
    UIGraphicsPopContext();
    CGContextRelease(ctx); CGColorSpaceRelease(cs);
    NSData *d = [NSData dataWithBytes:buf length:S * S];
    free(buf);
    return d;
}
static double SPFingerprintDistance(NSData *a, NSData *b) {
    if (!a || !b || a.length != b.length) return 1e9;
    const unsigned char *x = a.bytes, *y = b.bytes;
    double sum = 0;
    for (NSUInteger i = 0; i < a.length; i++) sum += abs((int)x[i] - (int)y[i]);
    return sum / a.length;
}
static NSInteger SPImageURLScore(NSString *l) {
    if ([l containsString:@"/large/"] || [l containsString:@"/original/"] ||
        [l containsString:@"/mw2000/"] || [l containsString:@"/osj1080/"]) return 10;
    if ([l containsString:@"/bmiddle/"] || [l containsString:@"/mw690/"]) return 5;
    if ([l containsString:@"thumbnail"] || [l containsString:@"/small/"]) return -10;
    return 0;
}

static void SPSaveCurrentImage(UIImage *displayed) {
    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly
        handler:^(PHAuthorizationStatus st) {
        if (st != PHAuthorizationStatusAuthorized && st != PHAuthorizationStatusLimited) {
            dispatch_async(dispatch_get_main_queue(), ^{
                SPSaving = NO;
                [SPDownloadButton setTitle:@"⬇ 下载" forState:UIControlStateNormal];
                SPDownloadButton.enabled = YES;
            });
            SPToast(@"没有相册添加权限"); return;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSArray *recent;
            @synchronized (SPRecentURLs) { recent = [SPRecentURLs copy]; }
            NSTimeInterval now = NSDate.date.timeIntervalSince1970;
            // candidate stills: newest pid first, best URL per pid
            NSMutableDictionary *bestByPid = [NSMutableDictionary dictionary];
            NSMutableArray *pidOrder = [NSMutableArray array];
            NSMutableArray *liveURLs = [NSMutableArray array];
            for (NSDictionary *e in recent.reverseObjectEnumerator) {
                if (now - [e[@"time"] doubleValue] > 900) continue;
                NSString *url = e[@"url"], *l = url.lowercaseString;
                NSString *pid = SPPidFromURLString(url);
                if (!pid) continue;
                if ([l containsString:@"livephoto"] || [l hasSuffix:@".mov"] ||
                    [l containsString:@".mov?"] || [l containsString:@".mov%"]) {
                    [liveURLs addObject:@{@"pid": pid, @"url": SPNormalizeLive(url)}];
                    continue;
                }
                if (![l containsString:@"sinaimg"]) continue;
                if (!bestByPid[pid]) [pidOrder addObject:pid];
                if (!bestByPid[pid] ||
                    SPImageURLScore(l) > SPImageURLScore([bestByPid[pid] lowercaseString]))
                    bestByPid[pid] = url;
            }
            NSData *target = SPFingerprint(displayed);
            NSString *matchedPid = nil; NSURL *matchedFile = nil; double bestDist = 1e9;
            NSInteger tried = 0;
            for (NSString *pid in pidOrder) {
                if (tried++ >= 8) break;
                NSURL *f = SPDownloadSync(bestByPid[pid], @"jpg");
                if (!f) continue;
                UIImage *img = [UIImage imageWithContentsOfFile:f.path];
                double d = SPFingerprintDistance(target, SPFingerprint(img));
                if (d < bestDist) { bestDist = d; matchedPid = pid; matchedFile = f; }
                if (d < 6) break; // clearly the same image
            }
            NSString *msg = nil;
            if (matchedFile && bestDist < 20) {
                NSMutableArray *lives = [NSMutableArray array];
                for (NSDictionary *e in liveURLs)
                    if ([e[@"pid"] isEqualToString:matchedPid]) [lives addObject:e[@"url"]];
                [lives addObject:SPNormalizeLive([NSString stringWithFormat:
                    @"https://livephoto.us.sinaimg.cn/%@.mov", matchedPid])];
                BOOL savedLive = NO;
                for (NSString *live in lives) {
                    NSURL *video = SPDownloadSync(live, @"mov");
                    if (video && SPSavePairSync(matchedFile, video)) {
                        savedLive = YES; break;
                    }
                }
                if (savedLive) msg = @"已保存 Live 图（带声音）";
                else msg = SPSaveImageSync(matchedFile)
                    ? @"已保存图片（这张不是 Live 图）" : @"保存失败";
            } else {
                // no original matched (e.g. served from cache): save what's on screen
                NSData *jpeg = UIImageJPEGRepresentation(displayed, 0.95);
                NSURL *f = [NSURL fileURLWithPath:[NSTemporaryDirectory()
                    stringByAppendingPathComponent:[NSUUID.UUID.UUIDString
                        stringByAppendingPathExtension:@"jpg"]]];
                msg = (jpeg && [jpeg writeToURL:f atomically:YES] && SPSaveImageSync(f))
                    ? @"已保存当前图片" : @"保存失败";
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                SPSaving = NO;
                [SPDownloadButton setTitle:@"⬇ 下载" forState:UIControlStateNormal];
                SPDownloadButton.enabled = YES;
            });
            SPToast(msg);
        });
    }];
}

// ---------- detect full-screen image viewer, show button below image ----------
static BOOL SPColorIsDark(UIColor *c) {
    if (!c) return NO;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (![c getRed:&r green:&g blue:&b alpha:&a]) {
        CGFloat white = 0;
        if (![c getWhite:&white alpha:&a]) return NO;
        r = g = b = white;
    }
    return a > 0.5 && (0.299 * r + 0.587 * g + 0.114 * b) < 0.18;
}
static void SPCollectImageViews(UIView *v, NSMutableArray<UIImageView *> *out) {
    if (v.hidden || v.alpha < 0.05) return;
    if (v == SPDownloadButton) return;
    if ([v isKindOfClass:UIImageView.class]) [out addObject:(UIImageView *)v];
    for (UIView *sub in v.subviews) SPCollectImageViews(sub, out);
}
static BOOL SPHasVisibleTabBar(UIView *v) {
    if (v.hidden || v.alpha < 0.05) return NO;
    if ([v isKindOfClass:UITabBar.class] && v.bounds.size.height > 30) return YES;
    for (UIView *sub in v.subviews) if (SPHasVisibleTabBar(sub)) return YES;
    return NO;
}
static UIImageView *SPFindViewerImage(UIWindow *w) {
    UIViewController *top = SPRootVC();
    if ([top isKindOfClass:UIAlertController.class]) return nil;
    NSString *vcName = NSStringFromClass(top.class).lowercaseString;
    BOOL viewerVC = [vcName containsString:@"photo"] || [vcName containsString:@"image"] ||
        [vcName containsString:@"browser"] || [vcName containsString:@"media"] ||
        [vcName containsString:@"gallery"] || [vcName containsString:@"picture"];
    BOOL presented = top.presentingViewController != nil;
    BOOL tabBarVisible = SPHasVisibleTabBar(w);
    NSMutableArray *ivs = [NSMutableArray array];
    SPCollectImageViews(w, ivs);
    UIImageView *best = nil; CGFloat bestArea = 0;
    CGSize ws = w.bounds.size;
    for (UIImageView *iv in ivs) {
        if (!iv.image || iv.image.size.width < 200 || iv.image.size.height < 200) continue;
        CGRect r = [iv convertRect:iv.bounds toView:nil];
        CGRect vis = CGRectIntersection(r, w.bounds);
        if (CGRectIsNull(vis)) continue;
        BOOL bigEnough = (vis.size.width >= ws.width * 0.85 &&
                          vis.size.height >= ws.height * 0.20) ||
                         (vis.size.height >= ws.height * 0.45 &&
                          vis.size.width >= ws.width * 0.5);
        if (!bigEnough) continue;
        if (fabs(CGRectGetMidX(vis) - ws.width / 2) > ws.width * 0.2) continue;
        BOOL darkFullScreen = NO, paging = NO;
        for (UIView *a = iv; a; a = a.superview) {
            CGRect ar = [a convertRect:a.bounds toView:nil];
            if (SPColorIsDark(a.backgroundColor) &&
                ar.size.width >= ws.width * 0.9 && ar.size.height >= ws.height * 0.85)
                darkFullScreen = YES;
            if ([a isKindOfClass:UIScrollView.class] &&
                ((UIScrollView *)a).pagingEnabled) paging = YES;
        }
        // Timeline (tab bar visible, not presented) must not trigger,
        // even in dark mode with a large single image.
        BOOL inViewer = viewerVC || paging || presented ||
                        (darkFullScreen && !tabBarVisible);
        if (!inViewer) continue;
        CGFloat area = vis.size.width * vis.size.height;
        if (area > bestArea) { bestArea = area; best = iv; }
    }
    return best;
}
static void SPUpdateButton(void) {
    UIWindow *w = SPWindow(); if (!w) return;
    if (!SPDownloadButton) {
        SPDownloadButton = [UIButton buttonWithType:UIButtonTypeCustom];
        SPDownloadButton.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
        SPDownloadButton.layer.cornerRadius = 22;
        SPDownloadButton.layer.borderWidth = 1;
        SPDownloadButton.layer.borderColor =
            [UIColor colorWithWhite:1 alpha:0.65].CGColor;
        [SPDownloadButton setTitle:@"⬇ 下载" forState:UIControlStateNormal];
        [SPDownloadButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        SPDownloadButton.titleLabel.font = [UIFont boldSystemFontOfSize:16];
        [SPDownloadButton addTarget:[SeePlugin class] action:@selector(downloadTapped)
                   forControlEvents:UIControlEventTouchUpInside];
    }
    UIImageView *iv = SPFindViewerImage(w);
    SPCurrentImageView = iv;
    if (!iv) { SPDownloadButton.hidden = YES; return; }
    if (SPDownloadButton.superview != w) [w addSubview:SPDownloadButton];
    CGFloat bw = 128, bh = 44;
    SPDownloadButton.frame = CGRectMake((w.bounds.size.width - bw) / 2,
        w.bounds.size.height - w.safeAreaInsets.bottom - bh - 28, bw, bh);
    SPDownloadButton.hidden = NO;
    [w bringSubviewToFront:SPDownloadButton];
}

@implementation SeePlugin
+ (void)load {
    SPRecentURLs = [NSMutableArray array];
    SPSwizzle(NSURLSession.class, @selector(dataTaskWithRequest:),
              @selector(sp_dataTaskWithRequest:));
    SPSwizzle(NSURLSession.class, @selector(dataTaskWithURL:),
              @selector(sp_dataTaskWithURL:));
    SPSwizzle(NSURLSession.class, @selector(dataTaskWithRequest:completionHandler:),
              @selector(sp_dataTaskWithRequest:completionHandler:));
    SPSwizzle(NSURLSession.class, @selector(dataTaskWithURL:completionHandler:),
              @selector(sp_dataTaskWithURL:completionHandler:));
    SPSwizzle(NSURLSession.class, @selector(downloadTaskWithRequest:),
              @selector(sp_downloadTaskWithRequest:));
    SPSwizzle(NSURLSession.class, @selector(downloadTaskWithURL:),
              @selector(sp_downloadTaskWithURL:));
    SPSwizzle(NSURLSession.class, @selector(downloadTaskWithRequest:completionHandler:),
              @selector(sp_downloadTaskWithRequest:completionHandler:));
    SPSwizzle(NSURLSession.class, @selector(downloadTaskWithURL:completionHandler:),
              @selector(sp_downloadTaskWithURL:completionHandler:));
    if (class_getInstanceMethod(UIImageView.class, @selector(sd_setImageWithURL:)))
        SPSwizzle(UIImageView.class, @selector(sd_setImageWithURL:),
                  @selector(sp_sd_setImageWithURL:));
    if (class_getInstanceMethod(UIImageView.class, @selector(yy_setImageWithURL:)))
        SPSwizzle(UIImageView.class, @selector(yy_setImageWithURL:),
                  @selector(sp_yy_setImageWithURL:));
    if (class_getInstanceMethod(UIImageView.class, @selector(setImageWithURL:)))
        SPSwizzle(UIImageView.class, @selector(setImageWithURL:),
                  @selector(sp_setImageWithURL:));
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSTimer scheduledTimerWithTimeInterval:0.4 repeats:YES
            block:^(NSTimer *t) { SPUpdateButton(); }];
    });
}
+ (void)downloadTapped {
    if (SPSaving) return;
    UIImage *img = SPCurrentImageView.image;
    if (!img) { SPToast(@"没识别到当前图片"); return; }
    SPSaving = YES;
    [SPDownloadButton setTitle:@"保存中…" forState:UIControlStateNormal];
    SPDownloadButton.enabled = NO;
    SPSaveCurrentImage(img);
}
@end
