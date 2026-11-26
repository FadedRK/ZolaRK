#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>
#import <zlib.h>
#import <math.h>
#import <stdint.h>
#import <stdbool.h>

#import "ZolaVoicePCMInjector.h"

static NSString * const ZVModeKey = @"ZolaVoiceDurationMode";
static NSString * const ZVCustomDurationKey = @"ZolaVoiceCustomDuration";

static NSString *ZVLibraryPath(void) {
    NSURL *base = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                                          inDomains:NSUserDomainMask] firstObject];
    NSURL *folder = [base URLByAppendingPathComponent:@"ZolaCN/VoicePacks" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:folder
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:nil];
    return folder.path;
}

static uint16_t ZVZip16(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t ZVZip32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static BOOL ZVSafeZipEntryName(NSString *name) {
    if (!name.length || [name hasPrefix:@"/"] || [name containsString:@"\\"]) return NO;
    for (NSString *part in [name componentsSeparatedByString:@"/"]) {
        if ([part isEqualToString:@".."] || [part isEqualToString:@"."]) return NO;
    }
    return YES;
}

static BOOL ZVExtractZip(NSURL *zipURL, NSString *folder, NSUInteger *importedCount, NSError **outError) {
    NSData *archive = [NSData dataWithContentsOfURL:zipURL options:NSDataReadingMappedIfSafe error:outError];
    if (!archive || archive.length < 22) return NO;
    const uint8_t *bytes = archive.bytes;
    NSUInteger searchStart = archive.length > 65557 ? archive.length - 65557 : 0;
    NSInteger eocd = -1;
    for (NSInteger i = (NSInteger)archive.length - 22; i >= (NSInteger)searchStart; i--) {
        if ((NSUInteger)i + 22 <= archive.length && ZVZip32(bytes + i) == 0x06054b50) {
            eocd = i;
            break;
        }
    }
    if (eocd < 0) {
        if (outError) *outError = [NSError errorWithDomain:@"ZolaVoiceZIP" code:1 userInfo:@{NSLocalizedDescriptionKey:@"ZIP 文件目录损坏或格式不受支持"}];
        return NO;
    }
    uint16_t disk = ZVZip16(bytes + eocd + 4);
    uint16_t centralDisk = ZVZip16(bytes + eocd + 6);
    uint16_t entriesOnDisk = ZVZip16(bytes + eocd + 8);
    uint16_t entries = ZVZip16(bytes + eocd + 10);
    uint32_t centralSize = ZVZip32(bytes + eocd + 12);
    uint32_t centralOffset = ZVZip32(bytes + eocd + 16);
    if (disk != 0 || centralDisk != 0 || entriesOnDisk != entries ||
        (uint64_t)centralOffset + centralSize > (uint64_t)eocd) {
        if (outError) *outError = [NSError errorWithDomain:@"ZolaVoiceZIP" code:2 userInfo:@{NSLocalizedDescriptionKey:@"不支持分卷或 ZIP64 压缩包"}];
        return NO;
    }

    NSSet *allowed = [NSSet setWithArray:@[@"mp3",@"m4a",@"wav",@"caf",@"aac",@"aif",@"aiff"]];
    NSUInteger imported = 0;
    uint64_t totalOutput = 0;
    uint32_t cursor = centralOffset;
    for (uint16_t index = 0; index < entries; index++) {
        if ((uint64_t)cursor + 46 > archive.length || ZVZip32(bytes + cursor) != 0x02014b50) break;
        const uint8_t *central = bytes + cursor;
        uint16_t flags = ZVZip16(central + 8);
        uint16_t method = ZVZip16(central + 10);
        uint32_t expectedCRC = ZVZip32(central + 16);
        uint32_t compressedSize = ZVZip32(central + 20);
        uint32_t uncompressedSize = ZVZip32(central + 24);
        uint16_t nameLength = ZVZip16(central + 28);
        uint16_t extraLength = ZVZip16(central + 30);
        uint16_t commentLength = ZVZip16(central + 32);
        uint32_t localOffset = ZVZip32(central + 42);
        uint64_t next = (uint64_t)cursor + 46 + nameLength + extraLength + commentLength;
        if (next > archive.length) break;
        NSString *entryName = [[NSString alloc] initWithBytes:central + 46 length:nameLength encoding:NSUTF8StringEncoding];
        cursor = (uint32_t)next;

        if (!ZVSafeZipEntryName(entryName) || [entryName hasSuffix:@"/"] ||
            (flags & 1) || (method != 0 && method != 8)) continue;
        NSString *extension = entryName.pathExtension.lowercaseString;
        if (![allowed containsObject:extension] || uncompressedSize == 0 ||
            uncompressedSize > 64U * 1024U * 1024U ||
            totalOutput + uncompressedSize > 256ULL * 1024ULL * 1024ULL) continue;

        if ((uint64_t)localOffset + 30 > archive.length ||
            ZVZip32(bytes + localOffset) != 0x04034b50) continue;
        const uint8_t *local = bytes + localOffset;
        uint16_t localFlags = ZVZip16(local + 6);
        uint16_t localMethod = ZVZip16(local + 8);
        uint16_t localNameLength = ZVZip16(local + 26);
        uint16_t localExtraLength = ZVZip16(local + 28);
        uint64_t dataOffset = (uint64_t)localOffset + 30 + localNameLength + localExtraLength;
        if (localFlags != flags || localMethod != method ||
            dataOffset + compressedSize > archive.length) continue;

        NSMutableData *output = [NSMutableData dataWithLength:uncompressedSize];
        if (method == 0) {
            if (compressedSize != uncompressedSize) continue;
            memcpy(output.mutableBytes, bytes + dataOffset, uncompressedSize);
        } else {
            z_stream stream = {0};
            stream.next_in = (Bytef *)(bytes + dataOffset);
            stream.avail_in = compressedSize;
            stream.next_out = (Bytef *)output.mutableBytes;
            stream.avail_out = uncompressedSize;
            if (inflateInit2(&stream, -MAX_WBITS) != Z_OK) continue;
            int status = inflate(&stream, Z_FINISH);
            BOOL valid = status == Z_STREAM_END && stream.total_out == uncompressedSize;
            inflateEnd(&stream);
            if (!valid) continue;
        }
        uLong crc = crc32(0L, Z_NULL, 0);
        crc = crc32(crc, (const Bytef *)output.bytes, (uInt)output.length);
        if ((uint32_t)crc != expectedCRC) continue;

        NSString *baseName = entryName.lastPathComponent;
        NSString *destination = [folder stringByAppendingPathComponent:baseName];
        if ([NSFileManager.defaultManager fileExistsAtPath:destination]) {
            destination = [folder stringByAppendingPathComponent:
                [NSString stringWithFormat:@"%@-%@.%@", baseName.stringByDeletingPathExtension, NSUUID.UUID.UUIDString, extension]];
        }
        if ([output writeToFile:destination options:NSDataWritingAtomic error:nil]) {
            imported++;
            totalOutput += uncompressedSize;
        }
    }
    if (importedCount) *importedCount = imported;
    if (!imported) {
        if (outError) *outError = [NSError errorWithDomain:@"ZolaVoiceZIP" code:3 userInfo:@{NSLocalizedDescriptionKey:@"压缩包中没有可用音频，或音频格式/压缩方式不受支持"}];
        return NO;
    }
    return YES;
}

void ZVOpenSettings(UIViewController *presentingViewController);
static void ZVOpenVoicePackPicker(UIViewController *presentingViewController);

static IMP ZVOriginalCreateAttachMediaView;
static IMP ZVOriginalGridLayoutSubviews;
static IMP ZVOriginalCellLayoutSubviews;
static BOOL ZVGridLayoutHookInstalled;
static BOOL ZVCellLayoutHookInstalled;
static const NSInteger ZVVoiceEntryTileTag = 0x5A56504B;
static const void *ZVVoiceEntryTargetKey = &ZVVoiceEntryTargetKey;

static BOOL ZVClassMatchesShortName(Class cls, NSString *shortName) {
    if (!cls || !shortName.length) return NO;
    NSString *suffix = [@"." stringByAppendingString:shortName];
    for (Class current = cls; current; current = class_getSuperclass(current)) {
        NSString *name = NSStringFromClass(current);
        if ([name isEqualToString:shortName] || [name hasSuffix:suffix]) return YES;
    }
    return NO;
}

static Class ZVResolveClassByShortName(NSString *shortName) {
    if (!shortName.length) return Nil;
    Class cls = NSClassFromString(shortName);
    if (!cls) cls = objc_getClass(shortName.UTF8String);
    if (cls) return cls;

    int capacity = objc_getClassList(NULL, 0);
    if (capacity <= 0) return Nil;
    Class *classes = (Class *)calloc((size_t)capacity, sizeof(Class));
    if (!classes) return Nil;
    int count = objc_getClassList(classes, capacity);
    NSString *suffix = [@"." stringByAppendingString:shortName];
    Class match = Nil;
    for (int i = 0; i < count; i++) {
        const char *rawName = class_getName(classes[i]);
        if (!rawName) continue;
        NSString *name = [NSString stringWithUTF8String:rawName];
        if ([name isEqualToString:shortName] || [name hasSuffix:suffix]) {
            match = classes[i];
            break;
        }
    }
    free(classes);
    return match;
}

static Method ZVFindDirectMethod(Class cls, SEL selector) {
    if (!cls || !selector) return NULL;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == selector) {
            found = methods[i];
            break;
        }
    }
    free(methods);
    return found;
}

static BOOL ZVInstallLayoutHook(Class targetClass, IMP replacement, IMP *original) {
    if (!targetClass || !replacement || !original) return NO;
    if (*original) return YES;

    SEL selector = @selector(layoutSubviews);
    Method direct = ZVFindDirectMethod(targetClass, selector);
    if (direct) {
        *original = method_setImplementation(direct, replacement);
        return (*original != NULL);
    }

    Method inherited = class_getInstanceMethod(targetClass, selector);
    if (!inherited) return NO;

    IMP inheritedIMP = method_getImplementation(inherited);
    const char *types = method_getTypeEncoding(inherited);
    if (class_addMethod(targetClass, selector, replacement, types)) {
        *original = inheritedIMP;
        return YES;
    }

    direct = ZVFindDirectMethod(targetClass, selector);
    if (direct) {
        *original = method_setImplementation(direct, replacement);
        return (*original != NULL);
    }
    return NO;
}

static UIViewController *ZVContainingViewController(UIView *view) {
    UIResponder *responder = view;
    while (responder) {
        if ([responder isKindOfClass:UIViewController.class]) return (UIViewController *)responder;
        responder = responder.nextResponder;
    }
    return nil;
}

static UIViewController *ZVTopViewControllerForWindow(UIWindow *window) {
    if (!window) return nil;
    UIViewController *top = window.rootViewController;
    for (NSUInteger depth = 0; top && depth < 20; depth++) {
        if (top.presentedViewController) {
            top = top.presentedViewController;
            continue;
        }
        if ([top isKindOfClass:UINavigationController.class]) {
            UIViewController *visible = ((UINavigationController *)top).visibleViewController;
            if (visible && visible != top) { top = visible; continue; }
        }
        if ([top isKindOfClass:UITabBarController.class]) {
            UIViewController *selected = ((UITabBarController *)top).selectedViewController;
            if (selected && selected != top) { top = selected; continue; }
        }
        break;
    }
    return top;
}

@interface ZVVoicePackEntryTarget : NSObject
@property (nonatomic, weak) UIView *entryView;
- (void)openVoicePacks;
@end

@implementation ZVVoicePackEntryTarget
- (void)openVoicePacks {
    UIView *entry = self.entryView;
    UIViewController *presenter = ZVContainingViewController(entry);
    if (!presenter) presenter = ZVTopViewControllerForWindow(entry.window);
    if (!presenter) return;
    if (presenter.presentedViewController) {
        UIViewController *top = ZVTopViewControllerForWindow(entry.window);
        if (top) presenter = top;
    }
    ZVOpenVoicePackPicker(presenter);
}
@end

@interface ZVVoiceEntryTileView : UIControl
@property (nonatomic, strong) UIView *circleView;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *titleView;
@end

@implementation ZVVoiceEntryTileView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.clipsToBounds = NO;
        self.userInteractionEnabled = YES;

        _circleView = [[UIView alloc] initWithFrame:CGRectZero];
        _circleView.backgroundColor = [UIColor colorWithRed:0.05 green:0.47 blue:0.93 alpha:1.0];
        _circleView.userInteractionEnabled = NO;
        [self addSubview:_circleView];

        _iconView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"waveform"]];
        if (!_iconView.image) _iconView.image = [UIImage systemImageNamed:@"mic.fill"];
        _iconView.tintColor = UIColor.whiteColor;
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView.userInteractionEnabled = NO;
        [_circleView addSubview:_iconView];

        _titleView = [[UILabel alloc] initWithFrame:CGRectZero];
        _titleView.text = @"语音包";
        _titleView.textAlignment = NSTextAlignmentCenter;
        _titleView.font = [UIFont systemFontOfSize:13.0];
        _titleView.textColor = UIColor.labelColor;
        _titleView.userInteractionEnabled = NO;
        [self addSubview:_titleView];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = CGRectGetWidth(self.bounds);
    CGFloat height = CGRectGetHeight(self.bounds);
    CGFloat circle = MIN(54.0, width * 0.58);
    CGFloat top = MAX(4.0, (height - circle - 22.0) * 0.5);
    _circleView.frame = CGRectMake((width - circle) * 0.5, top, circle, circle);
    _circleView.layer.cornerRadius = circle * 0.5;
    CGFloat icon = circle * 0.48;
    _iconView.frame = CGRectMake((circle - icon) * 0.5, (circle - icon) * 0.5, icon, icon);
    _titleView.frame = CGRectMake(1.0, CGRectGetMaxY(_circleView.frame) + 5.0, width - 2.0, 18.0);
}
@end

static UIView *ZVFindAnchorCellInGrid(UICollectionView *grid) {
    if (![grid isKindOfClass:UICollectionView.class]) return nil;
    NSArray<UICollectionViewCell *> *visible = grid.visibleCells;
    UICollectionViewCell *bestCell = nil;
    NSInteger maxItem = -1;

    for (UICollectionViewCell *cell in visible) {
        if (cell.tag == ZVVoiceEntryTileTag || cell.hidden || cell.alpha < 0.01) continue;
        NSIndexPath *indexPath = [grid indexPathForCell:cell];
        if (!indexPath) continue;
        if (indexPath.section == 0 && indexPath.item == 10) return cell;
        if (indexPath.item > maxItem) {
            maxItem = indexPath.item;
            bestCell = cell;
        }
    }
    if (bestCell) return bestCell;

    UIView *geometricBest = nil;
    CGFloat bestY = -CGFLOAT_MAX;
    CGFloat bestX = -CGFLOAT_MAX;
    for (UIView *candidate in grid.subviews) {
        if (candidate.tag == ZVVoiceEntryTileTag || candidate.hidden || candidate.alpha < 0.01) continue;
        BOOL isCandidate = [candidate isKindOfClass:UICollectionViewCell.class] ||
                           ZVClassMatchesShortName(candidate.class, @"InputFunctionCell");
        if (!isCandidate || CGRectGetWidth(candidate.bounds) < 40.0 ||
            CGRectGetHeight(candidate.bounds) < 40.0) continue;
        CGFloat y = CGRectGetMinY(candidate.frame);
        CGFloat x = CGRectGetMinX(candidate.frame);
        if (y > bestY + 1.0 || (fabs(y - bestY) <= 1.0 && x > bestX)) {
            bestY = y;
            bestX = x;
            geometricBest = candidate;
        }
    }
    return geometricBest;
}

static void ZVInjectOrUpdateVoiceEntryInGrid(UICollectionView *grid) {
    if (![grid isKindOfClass:UICollectionView.class]) return;
    if (!NSThread.isMainThread) {
        __weak UICollectionView *weakGrid = grid;
        dispatch_async(dispatch_get_main_queue(), ^{
            ZVInjectOrUpdateVoiceEntryInGrid(weakGrid);
        });
        return;
    }

    if (CGRectGetWidth(grid.bounds) < 200.0 || CGRectGetHeight(grid.bounds) < 80.0) return;

    UIView *anchorCell = ZVFindAnchorCellInGrid(grid);
    if (!anchorCell) return;

    CGRect cellFrame = anchorCell.frame;
    CGFloat cellWidth = CGRectGetWidth(cellFrame);
    CGFloat cellHeight = CGRectGetHeight(cellFrame);
    CGFloat targetX = CGRectGetMaxX(cellFrame);
    CGFloat availableWidth = CGRectGetMaxX(grid.bounds) - targetX;
    if (cellWidth < 40.0 || cellHeight < 40.0 || availableWidth < cellWidth * 0.65 ||
        CGRectGetMinY(cellFrame) < -cellHeight || CGRectGetMinY(cellFrame) > CGRectGetHeight(grid.bounds)) {
        return;
    }

    CGRect targetFrame = CGRectMake(targetX, CGRectGetMinY(cellFrame),
                                    MIN(cellWidth, availableWidth), cellHeight);

    ZVVoiceEntryTileView *tile = (ZVVoiceEntryTileView *)[grid viewWithTag:ZVVoiceEntryTileTag];
    if (![tile isKindOfClass:ZVVoiceEntryTileView.class]) {
        tile = [[ZVVoiceEntryTileView alloc] initWithFrame:targetFrame];
        tile.tag = ZVVoiceEntryTileTag;
        ZVVoicePackEntryTarget *target = [ZVVoicePackEntryTarget new];
        target.entryView = tile;
        [tile addTarget:target action:@selector(openVoicePacks) forControlEvents:UIControlEventTouchUpInside];
        objc_setAssociatedObject(tile, ZVVoiceEntryTargetKey, target, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [grid addSubview:tile];
    } else {
        tile.frame = targetFrame;
    }

    tile.hidden = NO;
    tile.alpha = 1.0;
    tile.userInteractionEnabled = YES;
    [grid bringSubviewToFront:tile];
}

static void ZVAttachmentGridLayoutSubviews(id self, SEL cmd) {
    if (ZVOriginalGridLayoutSubviews) {
        ((void (*)(id, SEL))ZVOriginalGridLayoutSubviews)(self, cmd);
    }
    ZVInjectOrUpdateVoiceEntryInGrid((UICollectionView *)self);
}

static void ZVAttachmentCellLayoutSubviews(id self, SEL cmd) {
    if (ZVOriginalCellLayoutSubviews) {
        ((void (*)(id, SEL))ZVOriginalCellLayoutSubviews)(self, cmd);
    }
    UIView *parent = ((UIView *)self).superview;
    while (parent && !ZVClassMatchesShortName(parent.class, @"InputFunctionCollectionView")) {
        parent = parent.superview;
    }
    if ([parent isKindOfClass:UICollectionView.class]) {
        ZVInjectOrUpdateVoiceEntryInGrid((UICollectionView *)parent);
    }
}

static void ZVInjectVoicePackEntry(id controller) {
    if (![controller isKindOfClass:UIViewController.class]) return;
    UIView *root = ((UIViewController *)controller).view;
    if (!root) return;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *view = stack.lastObject;
        [stack removeLastObject];
        if (ZVClassMatchesShortName(view.class, @"InputFunctionCollectionView") &&
            [view isKindOfClass:UICollectionView.class]) {
            ZVInjectOrUpdateVoiceEntryInGrid((UICollectionView *)view);
        }
        for (UIView *child in view.subviews) {
            if (!child.hidden && child.alpha > 0.01) [stack addObject:child];
        }
    }
}

static void ZVCreateAttachMediaView(id self, SEL cmd) {
    if (ZVOriginalCreateAttachMediaView) {
        ((void (*)(id, SEL))ZVOriginalCreateAttachMediaView)(self, cmd);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        ZVInjectVoicePackEntry(self);
    });
}

// ============================================================================
// Active Chat Controller Resolution (for auto-triggering VoiceBoardViewModel)
// ============================================================================

static UIViewController *ZVFindVoiceSenderInControllerTree(UIViewController *controller,
                                                           SEL selector,
                                                           NSHashTable<UIViewController *> *visited) {
    if (!controller || [visited containsObject:controller]) return nil;
    [visited addObject:controller];

    if ([controller respondsToSelector:selector]) return controller;

    UIViewController *found = ZVFindVoiceSenderInControllerTree(controller.presentingViewController, selector, visited);
    if (found) return found;
    found = ZVFindVoiceSenderInControllerTree(controller.parentViewController, selector, visited);
    if (found) return found;

    if ([controller isKindOfClass:UINavigationController.class]) {
        for (UIViewController *child in ((UINavigationController *)controller).viewControllers) {
            found = ZVFindVoiceSenderInControllerTree(child, selector, visited);
            if (found) return found;
        }
    }
    if ([controller isKindOfClass:UITabBarController.class]) {
        for (UIViewController *child in ((UITabBarController *)controller).viewControllers) {
            found = ZVFindVoiceSenderInControllerTree(child, selector, visited);
            if (found) return found;
        }
    }
    if ([controller isKindOfClass:UISplitViewController.class]) {
        for (UIViewController *child in ((UISplitViewController *)controller).viewControllers) {
            found = ZVFindVoiceSenderInControllerTree(child, selector, visited);
            if (found) return found;
        }
    }
    for (UIViewController *child in controller.childViewControllers) {
        found = ZVFindVoiceSenderInControllerTree(child, selector, visited);
        if (found) return found;
    }
    return ZVFindVoiceSenderInControllerTree(controller.presentedViewController, selector, visited);
}

static UIViewController *ZVResolveActiveChatController(UIViewController *preferredController) {
    SEL selector = sel_registerName("addSendingVoiceWithAudioItem:fileLink:uploading:source:");
    NSHashTable<UIViewController *> *visited =
        [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];

    UIViewController *sender = ZVFindVoiceSenderInControllerTree(preferredController, selector, visited);
    if (sender) return sender;

    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            if (windowScene.activationState != UISceneActivationStateForegroundActive &&
                windowScene.activationState != UISceneActivationStateForegroundInactive) continue;
            for (UIWindow *window in windowScene.windows) {
                if (!window.hidden && window.alpha > 0.01) [windows addObject:window];
            }
        }
    }

    [windows sortUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        if (a.isKeyWindow == b.isKeyWindow) return NSOrderedSame;
        return a.isKeyWindow ? NSOrderedAscending : NSOrderedDescending;
    }];

    for (UIWindow *window in windows) {
        sender = ZVFindVoiceSenderInControllerTree(window.rootViewController, selector, visited);
        if (sender) return sender;
    }
    return nil;
}

// ============================================================================
// Custom Outgoing Duration Hook (strictly skipped during voice-pack sends)
// ============================================================================

static const void *ZVCustomDurationAssociationKey = &ZVCustomDurationAssociationKey;
static IMP ZVOriginalAudioItemDuration;
static IMP ZVOriginalAddSendingVoice;
static BOOL ZVRuntimeHooksStarted;
static BOOL ZVDurationHookInstalled;
static BOOL ZVAddVoiceHookInstalled;
static BOOL ZVCreateAttachHookInstalled;

static NSString *ZVFormatDuration(NSTimeInterval duration) {
    NSInteger seconds = MAX(0, (NSInteger)llround(duration));
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(seconds / 60), (long)(seconds % 60)];
}

static double ZVAudioItemDuration(id self, SEL cmd) {
    NSNumber *custom = objc_getAssociatedObject(self, ZVCustomDurationAssociationKey);
    if (custom) return custom.doubleValue;
    return ZVOriginalAudioItemDuration ? ((double (*)(id, SEL))ZVOriginalAudioItemDuration)(self, cmd) : 0.0;
}

static void ZVAddSendingVoice(id self, SEL cmd, id audioItem, id fileLink,
                              BOOL uploading, long long source) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;

    if ([defaults integerForKey:ZVModeKey] == 1 && audioItem) {
        double seconds = [defaults doubleForKey:ZVCustomDurationKey];
        if (seconds <= 0) seconds = 5.0;
        seconds = MIN(seconds, 3600.0);
        objc_setAssociatedObject(audioItem, ZVCustomDurationAssociationKey, @(seconds),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (audioItem) {
        objc_setAssociatedObject(audioItem, ZVCustomDurationAssociationKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    if (ZVOriginalAddSendingVoice) {
        ((void (*)(id, SEL, id, id, BOOL, long long))ZVOriginalAddSendingVoice)
            (self, cmd, audioItem, fileLink, uploading, source);
    }
}

static void ZVHookDirectMethod(Class cls, SEL selector, IMP replacement, IMP *original) {
    if (!cls || !selector || !original) return;
    Method found = ZVFindDirectMethod(cls, selector);
    if (!found) return;
    *original = method_setImplementation(found, replacement);
}

static BOOL ZVInstallRuntimeHooksOnce(void) {
    BOOL pcmReady = [ZVPCMInjector installHooks];

    Class audioItem = NSClassFromString(@"CommFeatureBase.AudioItem");
    if (!audioItem) audioItem = NSClassFromString(@"_TtC15CommFeatureBase9AudioItem");
    Class baseChat = NSClassFromString(@"BaseChatTVC");
    Class gridClass = ZVResolveClassByShortName(@"InputFunctionCollectionView");
    Class cellClass = ZVResolveClassByShortName(@"InputFunctionCell");

    if (gridClass && !ZVGridLayoutHookInstalled) {
        ZVGridLayoutHookInstalled = ZVInstallLayoutHook(gridClass, (IMP)ZVAttachmentGridLayoutSubviews, &ZVOriginalGridLayoutSubviews);
    }
    if (cellClass && !ZVCellLayoutHookInstalled) {
        ZVCellLayoutHookInstalled = ZVInstallLayoutHook(cellClass, (IMP)ZVAttachmentCellLayoutSubviews, &ZVOriginalCellLayoutSubviews);
    }
    if (audioItem && !ZVDurationHookInstalled) {
        ZVHookDirectMethod(audioItem, sel_registerName("duration"), (IMP)ZVAudioItemDuration, &ZVOriginalAudioItemDuration);
        ZVDurationHookInstalled = (ZVOriginalAudioItemDuration != NULL);
    }
    if (baseChat && !ZVAddVoiceHookInstalled) {
        ZVHookDirectMethod(baseChat,
                           sel_registerName("addSendingVoiceWithAudioItem:fileLink:uploading:source:"),
                           (IMP)ZVAddSendingVoice, &ZVOriginalAddSendingVoice);
        ZVAddVoiceHookInstalled = (ZVOriginalAddSendingVoice != NULL);
    }
    if (baseChat && !ZVCreateAttachHookInstalled) {
        ZVHookDirectMethod(baseChat, sel_registerName("createAttachMediaView"),
                           (IMP)ZVCreateAttachMediaView, &ZVOriginalCreateAttachMediaView);
        ZVCreateAttachHookInstalled = (ZVOriginalCreateAttachMediaView != NULL);
    }

    return (pcmReady &&
            ZVGridLayoutHookInstalled &&
            ZVAddVoiceHookInstalled &&
            ZVDurationHookInstalled);
}

static void ZVScheduleRuntimeHookAttempt(NSUInteger attempt) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            if (ZVInstallRuntimeHooksOnce()) {
                NSLog(@"[ZolaCN][Voice] runtime hooks installed after %lu attempt(s)", (unsigned long)(attempt + 1));
            } else {
                ZVScheduleRuntimeHookAttempt(attempt + 1);
            }
        }
    });
}

void ZVInstall(void) {
    @synchronized ([NSObject class]) {
        if (ZVRuntimeHooksStarted) return;
        ZVRuntimeHooksStarted = YES;
    }
    [ZVPCMInjector installHooks];
    ZVScheduleRuntimeHookAttempt(0);
}

// ============================================================================
// Voice Pack Picker & Settings UI
// ============================================================================

@interface ZolaVoiceSettingsController : UITableViewController <UIDocumentPickerDelegate, AVAudioPlayerDelegate>
- (instancetype)initForVoiceSelectionFromController:(UIViewController *)controller;
@end

@implementation ZolaVoiceSettingsController {
    NSArray<NSURL *> *_audioFiles;
    AVAudioPlayer *_player;
    NSURL *_playingURL;
    __weak UIViewController *_voiceSendController;
    BOOL _selectionMode;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (instancetype)initForVoiceSelectionFromController:(UIViewController *)controller {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _voiceSendController = controller;
        _selectionMode = YES;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"语音增强";
    self.tableView.rowHeight = 58.0;
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"关闭"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(close)];
    [self reloadAudioFiles];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadAudioFiles];
}

- (void)close {
    [_player stop];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)reloadAudioFiles {
    NSArray<NSURL *> *urls = [[NSFileManager defaultManager]
        contentsOfDirectoryAtURL:[NSURL fileURLWithPath:ZVLibraryPath() isDirectory:YES]
        includingPropertiesForKeys:@[NSURLNameKey, NSURLIsRegularFileKey]
        options:NSDirectoryEnumerationSkipsHiddenFiles
        error:nil];
    NSMutableArray *valid = [NSMutableArray array];
    NSSet *extensions = [NSSet setWithArray:@[@"mp3", @"m4a", @"wav", @"caf", @"aac", @"aif", @"aiff"]];
    for (NSURL *url in urls) {
        if ([extensions containsObject:url.pathExtension.lowercaseString]) [valid addObject:url];
    }
    _audioFiles = [valid sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [a.lastPathComponent localizedCaseInsensitiveCompare:b.lastPathComponent];
    }];
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 2 : _audioFiles.count + 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"语音时长" : @"我的语音包";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) return @"真实模式保留实际时长；自定义模式修改发出语音（含语音包与普通录音）的时长属性，音频内容本身不变。";
    return @"支持单个音频或 ZIP 压缩包批量导入。支持 MP3、M4A、WAV、CAF、AAC、AIFF。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *reuse = @"ZVVoiceCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuse];
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.detailTextLabel.text = nil;
    cell.imageView.image = nil;
    cell.textLabel.textColor = UIColor.labelColor;

    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (indexPath.section == 0 && indexPath.row == 0) {
        cell.textLabel.text = @"时长模式";
        UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"真实", @"自定义"]];
        seg.selectedSegmentIndex = [defaults integerForKey:ZVModeKey] == 1 ? 1 : 0;
        [seg addTarget:self action:@selector(modeChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = seg;
    } else if (indexPath.section == 0) {
        cell.textLabel.text = @"自定义时长";
        double value = [defaults doubleForKey:ZVCustomDurationKey];
        if (value <= 0) value = 5.0;
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%.2f 秒", value];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (indexPath.row == 0) {
        cell.textLabel.text = @"导入语音包";
        cell.detailTextLabel.text = @"选择音频文件或 ZIP 压缩包批量导入";
        cell.imageView.image = [UIImage systemImageNamed:@"plus.circle"];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
        NSURL *url = _audioFiles[indexPath.row - 1];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
        NSTimeInterval duration = CMTimeGetSeconds(asset.duration);
        cell.textLabel.text = url.URLByDeletingPathExtension.lastPathComponent;
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · %@", ZVFormatDuration(duration), url.pathExtension.uppercaseString];
        cell.imageView.image = [UIImage systemImageNamed:@"waveform"];
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.accessoryView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"play.circle"]];
        cell.accessoryView.frame = CGRectMake(0, 0, 28, 28);
    }
    return cell;
}

- (void)modeChanged:(UISegmentedControl *)sender {
    [NSUserDefaults.standardUserDefaults setInteger:sender.selectedSegmentIndex forKey:ZVModeKey];
}

- (void)chooseDuration {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"自定义语音时长"
                                                                   message:@"输入目标时长（秒），支持小数，范围 0.1–3600 秒"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"例如：1.5 或 8";
        field.keyboardType = UIKeyboardTypeDecimalPad;
        double current = [NSUserDefaults.standardUserDefaults doubleForKey:ZVCustomDurationKey];
        field.text = current > 0 ? [NSString stringWithFormat:@"%.2f", current] : @"5";
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        NSString *raw = alert.textFields.firstObject.text ?: @"";
        NSScanner *scanner = [NSScanner scannerWithString:[raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]];
        double seconds = 0;
        BOOL valid = [scanner scanDouble:&seconds] && scanner.isAtEnd && isfinite(seconds) && seconds >= 0.1 && seconds <= 3600.0;
        if (!valid) {
            UIAlertController *error = [UIAlertController alertControllerWithTitle:@"时长无效"
                                                                           message:@"请输入 0.1 到 3600 之间的数字。"
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [error addAction:[UIAlertAction actionWithTitle:@"重新输入" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) { [self chooseDuration]; }]];
            [self presentViewController:error animated:YES completion:nil];
            return;
        }
        [NSUserDefaults.standardUserDefaults setDouble:seconds forKey:ZVCustomDurationKey];
        [self.tableView reloadData];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)importAudio {
    UTType *zipType = [UTType typeWithFilenameExtension:@"zip"];
    if (!zipType) zipType = [UTType typeWithIdentifier:@"public.data"];
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeAudio, zipType] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *folder = ZVLibraryPath();
    NSUInteger zipImported = 0;
    NSMutableArray<NSString *> *errors = [NSMutableArray array];
    for (NSURL *url in urls) {
        NSString *ext = url.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"zip"]) {
            NSError *zipError = nil;
            NSUInteger count = 0;
            if (ZVExtractZip(url, folder, &count, &zipError)) zipImported += count;
            else if (zipError.localizedDescription.length) [errors addObject:zipError.localizedDescription];
            continue;
        }
        if (![@[@"mp3", @"m4a", @"wav", @"caf", @"aac", @"aif", @"aiff"] containsObject:ext]) continue;
        NSString *base = url.lastPathComponent.stringByDeletingPathExtension;
        NSString *destination = [folder stringByAppendingPathComponent:url.lastPathComponent];
        if ([fm fileExistsAtPath:destination]) {
            destination = [folder stringByAppendingPathComponent:
                [NSString stringWithFormat:@"%@-%@.%@", base, NSUUID.UUID.UUIDString, ext]];
        }
        NSError *error = nil;
        if (![fm copyItemAtURL:url toURL:[NSURL fileURLWithPath:destination] error:&error]) {
            NSLog(@"[ZolaCN][Voice] import failed: %@", error);
        }
    }
    [self reloadAudioFiles];
    if (zipImported > 0 || errors.count > 0) {
        NSString *message = zipImported > 0 ? [NSString stringWithFormat:@"已从 ZIP 导入 %lu 个音频文件。", (unsigned long)zipImported] : @"没有导入任何音频文件。";
        if (errors.count) message = [message stringByAppendingFormat:@"\n%@", [errors componentsJoinedByString:@"\n"]];
        UIAlertController *result = [UIAlertController alertControllerWithTitle:@"语音包导入结果" message:message preferredStyle:UIAlertControllerStyleAlert];
        [result addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:result animated:YES completion:nil];
    }
}

- (void)playAudioAtURL:(NSURL *)url {
    if ([_playingURL isEqual:url] && _player.isPlaying) {
        [_player stop];
        _player = nil;
        _playingURL = nil;
        return;
    }
    [_player stop];
    NSError *error = nil;
    _player = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:&error];
    if (!_player || error) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法播放"
                                                                       message:error.localizedDescription ?: @"音频格式不受支持"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    _player.delegate = self;
    [_player prepareToPlay];
    [_player play];
    _playingURL = url;
}

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag {
    _playingURL = nil;
}

- (void)sendSelectedVoicePackAtURL:(NSURL *)url {
    [_player stop];
    _player = nil;
    _playingURL = nil;

    UIViewController *chatVC = ZVResolveActiveChatController(_voiceSendController);
    if (!chatVC) {
        UIAlertController *err = [UIAlertController alertControllerWithTitle:@"发送失败"
                                                                     message:@"未找到当前聊天窗口，请在聊天页内打开语音包"
                                                              preferredStyle:UIAlertControllerStyleAlert];
        [err addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:err animated:YES completion:nil];
        return;
    }

    __weak UIViewController *weakChat = chatVC;
    [self dismissViewControllerAnimated:YES completion:^{
        UIViewController *strongChat = weakChat;
        [ZVPCMInjector prepareAndSendVoicePackAtURL:url chatController:strongChat completion:^(BOOL autoTriggered, NSString * _Nullable errorMessage) {
            UIViewController *presenter = weakChat;
            if (!presenter || presenter.presentedViewController) return;

            if (errorMessage.length) {
                UIAlertController *err = [UIAlertController alertControllerWithTitle:@"语音包发送失败"
                                                                             message:errorMessage
                                                                      preferredStyle:UIAlertControllerStyleAlert];
                [err addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
                [presenter presentViewController:err animated:YES completion:nil];
            } else if (!autoTriggered) {
                UIAlertController *tip = [UIAlertController alertControllerWithTitle:@"语音包已就绪"
                                                                             message:@"未能自动拉起录音，请短按 1 秒原生语音按钮后松手，即可瞬间发完完整语音。"
                                                                      preferredStyle:UIAlertControllerStyleAlert];
                [tip addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
                [presenter presentViewController:tip animated:YES completion:nil];
            }
        }];
    }];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0) {
        if (indexPath.row == 1) [self chooseDuration];
        return;
    }
    if (indexPath.row == 0) {
        [self importAudio];
    } else {
        NSURL *url = _audioFiles[indexPath.row - 1];
        if (!_selectionMode) {
            [self playAudioAtURL:url];
            return;
        }
        UIAlertController *actions = [UIAlertController alertControllerWithTitle:url.lastPathComponent
                                                                         message:@"选择操作"
                                                                  preferredStyle:UIAlertControllerStyleActionSheet];
        [actions addAction:[UIAlertAction actionWithTitle:@"发送语音" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
            [self sendSelectedVoicePackAtURL:url];
        }]];
        [actions addAction:[UIAlertAction actionWithTitle:@"试听" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
            [self playAudioAtURL:url];
        }]];
        [actions addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        actions.popoverPresentationController.sourceView = self.tableView;
        actions.popoverPresentationController.sourceRect = [self.tableView rectForRowAtIndexPath:indexPath];
        [self presentViewController:actions animated:YES completion:nil];
    }
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == 1 && indexPath.row > 0;
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)style forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (style != UITableViewCellEditingStyleDelete || indexPath.section != 1 || indexPath.row == 0) return;
    NSURL *url = _audioFiles[indexPath.row - 1];
    if ([_playingURL isEqual:url]) { [_player stop]; _player = nil; _playingURL = nil; }
    [NSFileManager.defaultManager removeItemAtURL:url error:nil];
    [self reloadAudioFiles];
}

@end

void ZVOpenSettings(UIViewController *presentingViewController) {
    if (!presentingViewController) return;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:[ZolaVoiceSettingsController new]];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        nav.sheetPresentationController.detents = @[UISheetPresentationControllerDetent.largeDetent];
        nav.sheetPresentationController.prefersGrabberVisible = YES;
    }
    [presentingViewController presentViewController:nav animated:YES completion:nil];
}

static void ZVOpenVoicePackPicker(UIViewController *presentingViewController) {
    if (!presentingViewController || presentingViewController.presentedViewController) return;
    ZolaVoiceSettingsController *controller =
        [[ZolaVoiceSettingsController alloc] initForVoiceSelectionFromController:presentingViewController];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:controller];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        nav.sheetPresentationController.detents = @[UISheetPresentationControllerDetent.largeDetent];
        nav.sheetPresentationController.prefersGrabberVisible = YES;
    }
    [presentingViewController presentViewController:nav animated:YES completion:nil];
}
