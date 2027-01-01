#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>

// See plugin v6, injected into the official Weibo app.
// While viewing an image full-screen, a "下载" button appears below the
// image. Tapping it saves the image currently on screen; if it is a Live
// Photo, it saves one paired Live Photo with sound. No paste-link panel,
// no embedded credentials: it reuses image URLs the host app itself loads.

@interface SeePlugin : NSObject
+ (void)downloadTapped;
+ (void)downloadAllTapped;
@end

static NSMutableArray<NSDictionary *> *SPRecentURLs; // {url, time}
static UIButton *SPDownloadButton;
static UIButton *SPAllButton;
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
    @try {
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
    } @catch (NSException *e) {}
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
static NSURLRequest *SPRequestProfile(NSString *url, NSInteger profile) {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    if (profile == 1) {
        [r setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
            forHTTPHeaderField:@"User-Agent"];
        [r setValue:@"https://m.weibo.cn/" forHTTPHeaderField:@"Referer"];
    } else if (profile == 2) {
        [r setValue:@"curl/8.0" forHTTPHeaderField:@"User-Agent"];
    }
    r.timeoutInterval = 30;
    return r;
}
static NSURL *SPDownloadOnce(NSString *url, NSString *ext, NSInteger profile,
                             NSInteger *statusOut) {
    __block NSURL *result = nil; __block NSInteger status = 0;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[NSURLSession.sharedSession downloadTaskWithRequest:SPRequestProfile(url, profile)
        completionHandler:^(NSURL *tmp, NSURLResponse *resp, NSError *err) {
        status = [(NSHTTPURLResponse *)resp statusCode];
        if (tmp && !err && status >= 200 && status <= 299) {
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
    if (statusOut) *statusOut = status;
    return result;
}
static NSURL *SPDownloadSync(NSString *url, NSString *ext, NSInteger *statusOut) {
    NSInteger lastStatus = 0;
    for (NSNumber *profile in @[@0, @2, @1]) {
        NSInteger status = 0;
        NSURL *f = SPDownloadOnce(url, ext, profile.integerValue, &status);
        if (f) { if (statusOut) *statusOut = status; return f; }
        if (status) lastStatus = status;
    }
    if (statusOut) *statusOut = lastStatus;
    return nil;
}
static NSString *SPLiveIdentifier(NSURL *videoFile) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:videoFile options:nil];
    // metadata is not populated synchronously; must load it first
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [asset loadValuesAsynchronouslyForKeys:@[@"metadata", @"availableMetadataFormats"]
                         completionHandler:^{ dispatch_semaphore_signal(sem); }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
    NSMutableArray *items = [NSMutableArray arrayWithArray:asset.metadata ?: @[]];
    for (NSString *format in asset.availableMetadataFormats)
        [items addObjectsFromArray:[asset metadataForFormat:format] ?: @[]];
    for (AVMetadataItem *item in items)
        if ([item.identifier containsString:@"content.identifier"] && item.stringValue.length)
            return item.stringValue;
    return nil;
}
// MOV without a content identifier: mint one, export a copy carrying it
// (plus still-image-time), so Photos registers one paired Live Photo.
static NSURL *SPVideoWithMintedIdentifier(NSURL *videoFile, NSString *identifier) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:videoFile options:nil];
    AVAssetExportSession *exporter = [[AVAssetExportSession alloc]
        initWithAsset:asset presetName:AVAssetExportPresetPassthrough];
    if (!exporter) return nil;
    AVMutableMetadataItem *idItem = [AVMutableMetadataItem metadataItem];
    idItem.identifier = @"com.apple.quicktime.content.identifier";
    idItem.value = identifier;
    idItem.dataType = (__bridge NSString *)kCMMetadataBaseDataType_UTF8;
    AVMutableMetadataItem *timeItem = [AVMutableMetadataItem metadataItem];
    timeItem.identifier = @"com.apple.quicktime.still-image-time";
    timeItem.value = @0;
    timeItem.dataType = (__bridge NSString *)kCMMetadataBaseDataType_SInt8;
    exporter.metadata = @[idItem, timeItem];
    NSURL *dest = [NSURL fileURLWithPath:[NSTemporaryDirectory()
        stringByAppendingPathComponent:[NSUUID.UUID.UUIDString
            stringByAppendingPathExtension:@"mov"]]];
    exporter.outputURL = dest;
    exporter.outputFileType = AVFileTypeQuickTimeMovie;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [exporter exportAsynchronouslyWithCompletionHandler:^{
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
    return exporter.status == AVAssetExportSessionStatusCompleted ? dest : nil;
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
static BOOL SPSavePairAttempt(NSURL *paired, NSURL *video, NSError **errorOut) {
    __block BOOL ok = NO; __block NSError *error = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
        PHAssetCreationRequest *req = [PHAssetCreationRequest creationRequestForAsset];
        [req addResourceWithType:PHAssetResourceTypePhoto fileURL:paired options:nil];
        [req addResourceWithType:PHAssetResourceTypePairedVideo fileURL:video options:nil];
    } completionHandler:^(BOOL success, NSError *e) {
        ok = success; error = e; dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
    if (errorOut) *errorOut = error;
    return ok;
}
static NSURL *SPResizedStill(NSURL *imageFile, NSURL *videoFile) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:videoFile options:nil];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    UIImage *img = [UIImage imageWithContentsOfFile:imageFile.path];
    if (!track || !img) return nil;
    CGSize size = CGSizeApplyAffineTransform(track.naturalSize, track.preferredTransform);
    size = CGSizeMake(fabs(size.width), fabs(size.height));
    if (size.width < 10 || size.height < 10) return nil;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:size];
    UIImage *resized = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [img drawInRect:CGRectMake(0, 0, size.width, size.height)];
    }];
    NSData *jpeg = UIImageJPEGRepresentation(resized, 0.95);
    if (!jpeg) return nil;
    NSURL *dest = [NSURL fileURLWithPath:[NSTemporaryDirectory()
        stringByAppendingPathComponent:[NSUUID.UUID.UUIDString
            stringByAppendingPathExtension:@"jpg"]]];
    return [jpeg writeToURL:dest atomically:YES] ? dest : nil;
}
static BOOL SPSavePairSync(NSURL *imageFile, NSURL *videoFile, NSString **diag) {
    NSString *identifier = SPLiveIdentifier(videoFile);
    NSURL *video = videoFile;
    if (!identifier) {
        identifier = NSUUID.UUID.UUIDString;
        video = SPVideoWithMintedIdentifier(videoFile, identifier);
        if (!video) { if (diag) *diag = @"MOV 无配对标识且写入失败"; return NO; }
    }
    NSURL *paired = SPImageWithIdentifier(imageFile, identifier);
    if (!paired) { if (diag) *diag = @"图片写入配对标识失败"; return NO; }
    NSError *error = nil;
    if (SPSavePairAttempt(paired, video, &error)) return YES;
    // Photos can reject when still/video dimensions differ: resize and retry
    NSURL *resized = SPResizedStill(imageFile, video);
    NSURL *pairedResized = resized ? SPImageWithIdentifier(resized, identifier) : nil;
    if (pairedResized && SPSavePairAttempt(pairedResized, video, &error)) return YES;
    if (diag)
        *diag = [NSString stringWithFormat:@"相册拒绝配对 %@ %ld",
                 error.domain ?: @"", (long)error.code];
    return NO;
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

// The host image loader usually remembers which URL it loaded into the
// image view (sd_imageURL / yy_imageURL / imageURL) or its cell/model
// holds the pic URL. Reading that beats guessing from captured traffic.
static NSString *SPURLStringValue(id v) {
    if ([v isKindOfClass:NSURL.class]) {
        NSString *s = [(NSURL *)v absoluteString];
        return [s.lowercaseString containsString:@"sinaimg"] ? s : nil;
    }
    if ([v isKindOfClass:NSString.class] &&
        [[(NSString *)v lowercaseString] containsString:@"sinaimg"])
        return v;
    return nil;
}
static NSString *SPFindSinaURL(id obj, NSInteger depth, NSMutableSet *seen) {
    if (!obj || depth < 0) return nil;
    NSValue *key = [NSValue valueWithPointer:(__bridge void *)obj];
    if ([seen containsObject:key]) return nil;
    [seen addObject:key];
    NSString *direct = SPURLStringValue(obj);
    if (direct) return direct;
    for (NSString *name in @[@"sd_imageURL", @"yy_imageURL", @"imageURL",
                             @"picURL", @"originalImageURL", @"largeURL",
                             @"imageUrl", @"picUrl", @"url"]) {
        SEL sel = NSSelectorFromString(name);
        if (![obj respondsToSelector:sel]) continue;
        @try {
            NSString *found = SPURLStringValue(
                [obj performSelector:sel withObject:nil]);
            if (found) return found;
        } @catch (NSException *e) {}
    }
    if (depth == 0) return nil;
    for (Class cls = [obj class]; cls && cls != NSObject.class;
         cls = class_getSuperclass(cls)) {
        unsigned int count = 0;
        objc_property_t *props = class_copyPropertyList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            const char *attrs = property_getAttributes(props[i]);
            if (!attrs || attrs[1] != '@') continue; // object properties only
            NSString *name = @(property_getName(props[i]));
            if ([@[@"superview", @"subviews", @"window", @"layer",
                   @"gestureRecognizers", @"constraints", @"nextResponder",
                   @"rootViewController", @"presentedViewController",
                   @"presentingViewController", @"parentViewController",
                   @"childViewControllers", @"view", @"image",
                   @"highlightedImage", @"backgroundColor", @"tintColor"]
                 containsObject:name]) continue;
            id value = nil;
            @try { value = [obj valueForKey:name]; } @catch (NSException *e) {}
            if (!value) continue;
            NSString *found = SPURLStringValue(value);
            if (found) { free(props); return found; }
            if ([value isKindOfClass:NSArray.class]) {
                NSInteger n = 0;
                for (id item in (NSArray *)value) {
                    if (n++ >= 20) break;
                    found = SPFindSinaURL(item, depth - 1, seen);
                    if (found) { free(props); return found; }
                }
            } else if (![value isKindOfClass:NSString.class] &&
                       ![value isKindOfClass:NSNumber.class] &&
                       ![value isKindOfClass:UIImage.class] &&
                       ![value isKindOfClass:UIColor.class] &&
                       ![value isKindOfClass:NSData.class] &&
                       ![value isKindOfClass:NSDate.class]) {
                found = SPFindSinaURL(value, depth - 1, seen);
                if (found) { free(props); return found; }
            }
        }
        free(props);
    }
    return nil;
}
static NSString *SPCurrentImageURL(UIImageView *iv) {
    NSMutableSet *seen = [NSMutableSet set];
    NSInteger level = 0;
    for (UIView *v = iv; v && level++ < 6; v = v.superview) {
        NSString *found = SPFindSinaURL(v, 2, seen);
        if (found) return found;
    }
    return nil;
}
static NSString *SPUpgradeImageURL(NSString *url) {
    for (NSString *seg in @[@"/thumbnail/", @"/small/", @"/square/",
                            @"/orj360/", @"/orj480/", @"/bmiddle/",
                            @"/mw690/", @"/mw1024/"])
        if ([url containsString:seg])
            return [url stringByReplacingOccurrencesOfString:seg
                                                  withString:@"/large/"];
    return url;
}
static void SPCollectMedia(id obj, NSInteger depth, NSMutableSet *seen,
                           NSMutableArray *urls, NSMutableArray *mids) {
    if (!obj || depth < 0 || urls.count > 60) return;
    NSValue *key = [NSValue valueWithPointer:(__bridge void *)obj];
    if ([seen containsObject:key]) return;
    [seen addObject:key];
    if ([obj isKindOfClass:NSString.class] || [obj isKindOfClass:NSURL.class]) {
        NSString *str = [obj isKindOfClass:NSURL.class]
            ? [(NSURL *)obj absoluteString] : obj;
        NSString *l = str.lowercaseString;
        if (([l containsString:@"sinaimg"] || [l containsString:@"livephoto"]) &&
            [l hasPrefix:@"http"] && ![urls containsObject:str])
            [urls addObject:str];
        if ([str rangeOfString:@"^\\d{10,20}$"
                        options:NSRegularExpressionSearch].location != NSNotFound &&
            ![mids containsObject:str])
            [mids addObject:str];
        return;
    }
    if ([obj isKindOfClass:NSNumber.class]) {
        NSString *str = [(NSNumber *)obj stringValue];
        if (str.length >= 10 && str.length <= 20 && ![mids containsObject:str])
            [mids addObject:str];
        return;
    }
    if (depth == 0) return;
    if ([obj isKindOfClass:NSArray.class]) {
        NSInteger n = 0;
        for (id item in (NSArray *)obj) {
            if (n++ >= 30) break;
            SPCollectMedia(item, depth - 1, seen, urls, mids);
        }
        return;
    }
    if ([obj isKindOfClass:NSDictionary.class]) {
        for (id v in [(NSDictionary *)obj allValues])
            SPCollectMedia(v, depth - 1, seen, urls, mids);
        return;
    }
    for (NSString *name in @[@"sd_imageURL", @"yy_imageURL", @"imageURL",
                             @"picURL", @"originalImageURL", @"largeURL",
                             @"imageUrl", @"picUrl", @"url",
                             @"livePhotoURL", @"livephotoURL", @"videoURL"]) {
        SEL sel = NSSelectorFromString(name);
        if (![obj respondsToSelector:sel]) continue;
        @try {
            SPCollectMedia([obj performSelector:sel withObject:nil],
                           depth - 1, seen, urls, mids);
        } @catch (NSException *e) {}
    }
    for (Class cls = [obj class]; cls && cls != NSObject.class;
         cls = class_getSuperclass(cls)) {
        unsigned int count = 0;
        objc_property_t *props = class_copyPropertyList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            const char *attrs = property_getAttributes(props[i]);
            if (!attrs || attrs[1] != '@') continue;
            NSString *name = @(property_getName(props[i]));
            if ([@[@"superview", @"subviews", @"window", @"layer",
                   @"gestureRecognizers", @"constraints", @"nextResponder",
                   @"rootViewController", @"presentedViewController",
                   @"presentingViewController", @"parentViewController",
                   @"childViewControllers", @"view", @"image",
                   @"highlightedImage", @"backgroundColor", @"tintColor"]
                 containsObject:name]) continue;
            id value = nil;
            @try { value = [obj valueForKey:name]; } @catch (NSException *e) {}
            if (!value) continue;
            if ([value isKindOfClass:UIImage.class] ||
                [value isKindOfClass:UIColor.class] ||
                [value isKindOfClass:NSData.class] ||
                [value isKindOfClass:NSDate.class]) continue;
            SPCollectMedia(value, depth - 1, seen, urls, mids);
        }
        free(props);
    }
}
static NSDictionary *SPCurrentMedia(UIImageView *iv) {
    NSMutableArray *urls = [NSMutableArray array];
    NSMutableArray *mids = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    NSInteger level = 0;
    for (UIView *v = iv; v && level++ < 6; v = v.superview)
        SPCollectMedia(v, 3, seen, urls, mids);
    return @{@"urls": urls, @"mids": mids};
}
// Live URLs from the status API, matched to this pic's pid when possible
static void SPCollectLiveFromJSON(id obj, NSString *pid,
                                  NSMutableArray *matched,
                                  NSMutableArray *all) {
    if ([obj isKindOfClass:NSString.class]) {
        NSString *l = [(NSString *)obj lowercaseString];
        if ([l hasPrefix:@"http"] &&
            ([l containsString:@"livephoto"] || [l containsString:@".mov"]) &&
            ![all containsObject:obj])
            [all addObject:SPNormalizeLive(obj)];
        return;
    }
    if ([obj isKindOfClass:NSArray.class]) {
        for (id v in (NSArray *)obj) SPCollectLiveFromJSON(v, pid, matched, all);
        return;
    }
    if ([obj isKindOfClass:NSDictionary.class]) {
        NSDictionary *d = obj;
        BOOL hit = pid && d[pid] != nil;
        if (!hit && pid) {
            for (id v in d.allValues)
                if ([v isKindOfClass:NSString.class] &&
                    [(NSString *)v containsString:pid]) { hit = YES; break; }
        }
        if (hit) {
            NSMutableArray *sub = [NSMutableArray array];
            SPCollectLiveFromJSON(d.allValues, nil, matched, sub);
            for (NSString *u in sub)
                if (![matched containsObject:u]) [matched addObject:u];
        }
        for (id v in d.allValues) SPCollectLiveFromJSON(v, pid, matched, all);
    }
}
static NSArray *SPLiveURLsFromAPI(NSArray *mids, NSString *pid) {
    for (NSString *mid in mids) {
        NSString *url = [@"https://m.weibo.cn/statuses/show?id="
                         stringByAppendingString:mid];
        __block NSData *data = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [[NSURLSession.sharedSession dataTaskWithRequest:SPRequestProfile(url, 1)
            completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            data = d; dispatch_semaphore_signal(sem);
        }] resume];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC));
        id obj = data ? [NSJSONSerialization JSONObjectWithData:data
                                                        options:0 error:nil] : nil;
        if (!obj) continue;
        NSMutableArray *matched = [NSMutableArray array];
        NSMutableArray *all = [NSMutableArray array];
        SPCollectLiveFromJSON(obj, pid, matched, all);
        if (matched.count) return matched;
        if (all.count) return all;
    }
    return @[];
}
static void SPFinishSaving(NSString *msg) {
    dispatch_async(dispatch_get_main_queue(), ^{
        SPSaving = NO;
        [SPDownloadButton setTitle:@"⬇ 下载" forState:UIControlStateNormal];
        [SPAllButton setTitle:@"下载全部" forState:UIControlStateNormal];
        SPDownloadButton.enabled = YES; SPAllButton.enabled = YES;
    });
    if (msg) SPToast(msg);
}
// Returns {bestByPid, pidOrder (newest first), liveURLs}
static NSDictionary *SPRecentCandidates(NSTimeInterval maxAge) {
    NSArray *recent;
    @synchronized (SPRecentURLs) { recent = [SPRecentURLs copy]; }
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    NSMutableDictionary *bestByPid = [NSMutableDictionary dictionary];
    NSMutableArray *pidOrder = [NSMutableArray array];
    NSMutableArray *liveURLs = [NSMutableArray array];
    for (NSDictionary *e in recent.reverseObjectEnumerator) {
        if (now - [e[@"time"] doubleValue] > maxAge) continue;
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
    return @{@"bestByPid": bestByPid, @"pidOrder": pidOrder, @"liveURLs": liveURLs};
}
// 2 = saved Live Photo, 1 = saved still only, 0 = failed
static NSInteger SPSavePidSync(NSString *pid, NSURL *stillFile,
                               NSArray *liveURLs, NSArray *extraLives,
                               NSArray *mids, NSString **diag) {
    NSMutableArray *lives = [NSMutableArray array];
    for (NSString *u in extraLives ?: @[])
        if (![lives containsObject:u]) [lives addObject:SPNormalizeLive(u)];
    for (NSDictionary *e in liveURLs)
        if ([e[@"pid"] isEqualToString:pid] && ![lives containsObject:e[@"url"]])
            [lives addObject:e[@"url"]];
    [lives addObject:SPNormalizeLive([NSString stringWithFormat:
        @"https://livephoto.us.sinaimg.cn/%@.mov", pid])];
    BOOL gotVideo = NO; NSInteger lastStatus = 0;
    for (NSString *live in lives) {
        NSInteger status = 0;
        NSURL *video = SPDownloadSync(live, @"mov", &status);
        if (status) lastStatus = status;
        if (!video) continue;
        gotVideo = YES;
        if (SPSavePairSync(stillFile, video, diag)) return 2;
    }
    if (!gotVideo && mids.count) {
        // derived MOV 404s for some pics: ask the status API for the
        // exact live_photo URL the server issued for this post
        for (NSString *live in SPLiveURLsFromAPI(mids, pid)) {
            if ([lives containsObject:live]) continue;
            NSInteger status = 0;
            NSURL *video = SPDownloadSync(live, @"mov", &status);
            if (status) lastStatus = status;
            if (!video) continue;
            gotVideo = YES;
            if (SPSavePairSync(stillFile, video, diag)) return 2;
        }
    }
    if (!gotVideo && diag)
        *diag = [NSString stringWithFormat:@"Live 视频下载失败 HTTP %ld", (long)lastStatus];
    return SPSaveImageSync(stillFile) ? 1 : 0;
}
static void SPWithPhotoAuth(void (^work)(void)) {
    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly
        handler:^(PHAuthorizationStatus st) {
        if (st != PHAuthorizationStatusAuthorized && st != PHAuthorizationStatusLimited) {
            SPFinishSaving(@"没有相册添加权限"); return;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), work);
    }];
}
static void SPSaveCurrentImage(UIImage *displayed, NSDictionary *media) {
    SPWithPhotoAuth(^{
        NSDictionary *c = SPRecentCandidates(900);
        NSString *knownURL = nil;
        NSMutableArray *collectedLives = [NSMutableArray array];
        for (NSString *u in media[@"urls"] ?: @[]) {
            NSString *l = u.lowercaseString;
            if ([l containsString:@"livephoto"] || [l containsString:@".mov"])
                [collectedLives addObject:u];
            else if (!knownURL) knownURL = u;
        }
        NSString *knownPid = knownURL ? SPPidFromURLString(knownURL) : nil;
        if (knownPid) {
            NSURL *still = SPDownloadSync(SPUpgradeImageURL(knownURL), @"jpg", nil);
            if (!still) {
                NSData *jpeg = UIImageJPEGRepresentation(displayed, 0.95);
                still = [NSURL fileURLWithPath:[NSTemporaryDirectory()
                    stringByAppendingPathComponent:[NSUUID.UUID.UUIDString
                        stringByAppendingPathExtension:@"jpg"]]];
                if (!jpeg || ![jpeg writeToURL:still atomically:YES]) still = nil;
            }
            if (still) {
                NSString *diag = nil;
                NSInteger r = SPSavePidSync(knownPid, still, c[@"liveURLs"],
                    collectedLives, media[@"mids"], &diag);
                SPFinishSaving(r == 2 ? @"已保存 Live 图（带声音）"
                    : r == 1 ? [NSString stringWithFormat:@"已保存图片（%@）", diag]
                             : @"保存失败");
                return;
            }
        }
        NSDictionary *bestByPid = c[@"bestByPid"];
        NSData *target = SPFingerprint(displayed);
        NSString *matchedPid = nil; NSURL *matchedFile = nil; double bestDist = 1e9;
        NSInteger tried = 0;
        for (NSString *pid in c[@"pidOrder"]) {
            if (tried++ >= 8) break;
            NSURL *f = SPDownloadSync(bestByPid[pid], @"jpg", nil);
            if (!f) continue;
            UIImage *img = [UIImage imageWithContentsOfFile:f.path];
            double d = SPFingerprintDistance(target, SPFingerprint(img));
            if (d < bestDist) { bestDist = d; matchedPid = pid; matchedFile = f; }
            if (d < 6) break;
        }
        NSString *msg = nil;
        if (matchedFile && bestDist < 20) {
            NSString *diag = nil;
            NSInteger r = SPSavePidSync(matchedPid, matchedFile, c[@"liveURLs"], nil, nil, &diag);
            if (r == 2) msg = @"已保存 Live 图（带声音）";
            else if (r == 1 && diag)
                msg = [NSString stringWithFormat:@"已保存图片（%@）", diag];
            else if (r == 1) msg = @"已保存图片（这张不是 Live 图）";
            else msg = @"保存失败";
        } else {
            NSData *jpeg = UIImageJPEGRepresentation(displayed, 0.95);
            NSURL *f = [NSURL fileURLWithPath:[NSTemporaryDirectory()
                stringByAppendingPathComponent:[NSUUID.UUID.UUIDString
                    stringByAppendingPathExtension:@"jpg"]]];
            msg = (jpeg && [jpeg writeToURL:f atomically:YES] && SPSaveImageSync(f))
                ? [NSString stringWithFormat:
                    @"已保存当前图片 v6（未匹配原图，候选 %ld 张）",
                    (long)[c[@"pidOrder"] count]]
                : @"保存失败";
        }
        SPFinishSaving(msg);
    });
}
static void SPSaveAllImages(void) {
    SPWithPhotoAuth(^{
        NSDictionary *c = SPRecentCandidates(300);
        NSDictionary *bestByPid = c[@"bestByPid"];
        // viewer loads this post's large images; take those, oldest first
        NSMutableArray *pids = [NSMutableArray array];
        for (NSString *pid in [c[@"pidOrder"] reverseObjectEnumerator])
            if (SPImageURLScore([bestByPid[pid] lowercaseString]) >= 10)
                [pids addObject:pid];
        if (!pids.count) { SPFinishSaving(@"没识别到这组图片，滑动看一遍再点下载全部"); return; }
        NSInteger live = 0, image = 0, failed = 0, n = 0;
        for (NSString *pid in pids) {
            if (n++ >= 18) break;
            NSURL *f = SPDownloadSync(bestByPid[pid], @"jpg", nil);
            if (!f) { failed++; continue; }
            NSInteger r = SPSavePidSync(pid, f, c[@"liveURLs"], nil, nil, nil);
            if (r == 2) live++; else if (r == 1) image++; else failed++;
        }
        SPFinishSaving([NSString stringWithFormat:
            @"完成：Live 图 %ld 张，图片 %ld 张%@",
            (long)live, (long)image,
            failed ? [NSString stringWithFormat:@"，失败 %ld 张", (long)failed] : @""]);
    });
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
    if (tabBarVisible && !presented && !viewerVC) return nil;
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
static UIButton *SPMakeButton(NSString *title, SEL action) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    b.layer.cornerRadius = 22;
    b.layer.borderWidth = 1;
    b.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.65].CGColor;
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    [b addTarget:[SeePlugin class] action:action
        forControlEvents:UIControlEventTouchUpInside];
    return b;
}
static void SPUpdateButton(void) {
    @try {
        UIWindow *w = SPWindow(); if (!w) return;
        if (!SPDownloadButton) {
            SPDownloadButton = SPMakeButton(@"⬇ 下载", @selector(downloadTapped));
            SPAllButton = SPMakeButton(@"下载全部", @selector(downloadAllTapped));
        }
        UIImageView *iv = SPFindViewerImage(w);
        SPCurrentImageView = iv;
        if (!iv) { SPDownloadButton.hidden = YES; SPAllButton.hidden = YES; return; }
        if (SPDownloadButton.superview != w) [w addSubview:SPDownloadButton];
        if (SPAllButton.superview != w) [w addSubview:SPAllButton];
        CGFloat bw = 112, bh = 44, gap = 12;
        CGFloat x = (w.bounds.size.width - bw * 2 - gap) / 2;
        CGFloat y = w.bounds.size.height - w.safeAreaInsets.bottom - bh - 28;
        SPDownloadButton.frame = CGRectMake(x, y, bw, bh);
        SPAllButton.frame = CGRectMake(x + bw + gap, y, bw, bh);
        SPDownloadButton.hidden = NO; SPAllButton.hidden = NO;
        [w bringSubviewToFront:SPDownloadButton];
        [w bringSubviewToFront:SPAllButton];
    } @catch (NSException *e) {
        SPDownloadButton.hidden = YES; SPAllButton.hidden = YES;
    }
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
    SPDownloadButton.enabled = NO; SPAllButton.enabled = NO;
    SPSaveCurrentImage(img, SPCurrentMedia(SPCurrentImageView));
}
+ (void)downloadAllTapped {
    if (SPSaving) return;
    SPSaving = YES;
    [SPAllButton setTitle:@"保存中…" forState:UIControlStateNormal];
    SPDownloadButton.enabled = NO; SPAllButton.enabled = NO;
    SPSaveAllImages();
}
@end
