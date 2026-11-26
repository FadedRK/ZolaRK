#import "ZolaMsgEditor.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/lock.h>

static NSInteger const ZMEMenuTypeClown = 99001;
static NSString * const ZMEEnabledDefaultsKey = @"ZolaMsgEditorEnabled";
static NSString * const ZMELanguageDefaultsKey = @"ZolaAntiRecallInterfaceLanguage";
static NSString * const ZMEEntryOrigKey = @"orig";
static NSString * const ZMEEntryEditedKey = @"edited";

#pragma mark - Global State & Original IMPs

static os_unfair_lock ZMEStoreLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *ZMEEditedMap = nil;
static NSHashTable *ZMETrackedEntities = nil;
static BOOL ZMEInstalled = NO;

static id (*ZMEOrigChatEntityMessage)(id, SEL) = NULL;
static void (*ZMEOrigParseDBDict)(id, SEL, id) = NULL;
static id (*ZMEOrigConvertCMessage)(id, SEL, id) = NULL;
static id (*ZMEOrigParseContextViewModels)(id, SEL, id, id) = NULL;
static void (*ZMEOrigDidTapItemType)(id, SEL, id, NSInteger) = NULL;
static void (*ZMEOrigConfigContextCell)(id, SEL, id, id) = NULL;

#pragma mark - Localization

static NSString *ZMELanguage(void) {
    NSString *lang = [[NSUserDefaults standardUserDefaults] stringForKey:ZMELanguageDefaultsKey];
    if ([lang isEqualToString:@"vi"] || [lang isEqualToString:@"en"]) return lang;
    return @"zh";
}

static NSString *ZMELocalized(NSString *zh, NSString *vi, NSString *en) {
    NSString *lang = ZMELanguage();
    if ([lang isEqualToString:@"vi"]) return vi;
    if ([lang isEqualToString:@"en"]) return en;
    return zh;
}

#pragma mark - Safe KVC / Runtime Helpers

static id ZMESafeValueForKey(id obj, NSString *key) {
    if (!obj || !key.length) return nil;
    @try {
        return [obj valueForKey:key];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

static void ZMESafeSetValueForKey(id obj, id value, NSString *key) {
    if (!obj || !key.length) return;
    @try {
        [obj setValue:value forKey:key];
    } @catch (__unused NSException *e) {
    }
}

static NSString *ZMEStringValue(id value) {
    if (!value || value == [NSNull null]) return nil;
    if ([value isKindOfClass:[NSString class]]) return (NSString *)value;
    if ([value respondsToSelector:@selector(stringValue)]) {
        @try {
            return [value stringValue];
        } @catch (__unused NSException *e) {
            return nil;
        }
    }
    return nil;
}

static BOOL ZMEValidText(NSString *s) {
    return [s isKindOfClass:[NSString class]] &&
           s.length > 0 &&
           ![s isEqualToString:@"<null>"] &&
           ![s isEqualToString:@"<Not Found>"];
}

static BOOL ZMEBoolSelector(id obj, const char *selName) {
    if (!obj) return NO;
    SEL sel = sel_registerName(selName);
    if (![obj respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
}

static int64_t ZMEInt64Selector(id obj, const char *selName) {
    if (!obj) return 0;
    SEL sel = sel_registerName(selName);
    if (![obj respondsToSelector:sel]) return 0;
    return ((int64_t (*)(id, SEL))objc_msgSend)(obj, sel);
}

static NSUInteger ZMEUIntSelector(id obj, const char *selName) {
    if (!obj) return 0;
    SEL sel = sel_registerName(selName);
    if (![obj respondsToSelector:sel]) return 0;
    return ((NSUInteger (*)(id, SEL))objc_msgSend)(obj, sel);
}

static id ZMEIdSelector(id obj, const char *selName) {
    if (!obj) return nil;
    SEL sel = sel_registerName(selName);
    if (![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static void ZMEVoidIdSelector(id obj, const char *selName, id arg) {
    if (!obj) return;
    SEL sel = sel_registerName(selName);
    if (![obj respondsToSelector:sel]) return;
    ((void (*)(id, SEL, id))objc_msgSend)(obj, sel, arg);
}

static void ZMEVoidBoolSelector(id obj, const char *selName, BOOL arg) {
    if (!obj) return;
    SEL sel = sel_registerName(selName);
    if (![obj respondsToSelector:sel]) return;
    ((void (*)(id, SEL, BOOL))objc_msgSend)(obj, sel, arg);
}

static void ZMEVoidNoArgSelector(id obj, const char *selName) {
    if (!obj) return;
    SEL sel = sel_registerName(selName);
    if (![obj respondsToSelector:sel]) return;
    ((void (*)(id, SEL))objc_msgSend)(obj, sel);
}

#pragma mark - Raw Message Access (No Hook Recursion)

static NSString *ZMERawEntityMessage(id entity) {
    if (!entity) return nil;
    if (ZMEOrigChatEntityMessage) {
        id val = ZMEOrigChatEntityMessage(entity, @selector(message));
        return ZMEStringValue(val);
    }
    Ivar ivar = class_getInstanceVariable(object_getClass(entity), "message");
    if (ivar) {
        return ZMEStringValue(object_getIvar(entity, ivar));
    }
    return ZMEStringValue(ZMESafeValueForKey(entity, @"message"));
}

static void ZMEWriteEntityMessageAndResetCaches(id entity, NSString *text) {
    if (!entity || !text) return;

    SEL setMsgSel = @selector(setMessage:);
    if ([entity respondsToSelector:setMsgSel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(entity, setMsgSel, text);
    } else {
        Ivar ivar = class_getInstanceVariable(object_getClass(entity), "message");
        if (ivar) {
            object_setIvar(entity, ivar, text);
        } else {
            ZMESafeSetValueForKey(entity, text, @"message");
        }
    }

    // Clear derived text/layout caches on ChatEntity so bubble text & height recompute
    ZMEVoidIdSelector(entity, "set_cachedMentionParsedString:", nil);
    ZMEVoidIdSelector(entity, "set_rtfMessage:", nil);
    ZMEVoidBoolSelector(entity, "set_needUpdateSize:", YES);
    ZMEVoidBoolSelector(entity, "set_shouldUpdateSubtitleParser:", YES);
}

static NSString *ZMEKeyForChatEntity(id entity) {
    if (!entity) return nil;

    NSString *msgId = ZMEStringValue(ZMEIdSelector(entity, "messageId"));
    if (ZMEValidText(msgId) && ![msgId isEqualToString:@"0"]) {
        return msgId;
    }

    int64_t globalId = ZMEInt64Selector(entity, "globalId");
    if (globalId > 0) {
        return [NSString stringWithFormat:@"g_%lld", (long long)globalId];
    }

    int64_t clientId = ZMEInt64Selector(entity, "clientId");
    if (clientId > 0) {
        return [NSString stringWithFormat:@"c_%lld", (long long)clientId];
    }

    NSString *msgKey = ZMEStringValue(ZMEIdSelector(entity, "getMessageKey"));
    if (ZMEValidText(msgKey)) {
        return msgKey;
    }

    return nil;
}

static BOOL ZMEIsEditableTextChatEntity(id entity) {
    if (!entity) return NO;
    if (!ZMEKeyForChatEntity(entity).length) return NO;

    NSUInteger mediaType = ZMEUIntSelector(entity, "mediatype");
    if (mediaType != 0) return NO;

    if (ZMEBoolSelector(entity, "isPhotoType") ||
        ZMEBoolSelector(entity, "isVideoType") ||
        ZMEBoolSelector(entity, "isVoiceType") ||
        ZMEBoolSelector(entity, "isFileType") ||
        ZMEBoolSelector(entity, "isStickerMessage") ||
        ZMEBoolSelector(entity, "isGifPhotoType") ||
        ZMEBoolSelector(entity, "isDoodleType") ||
        ZMEBoolSelector(entity, "isMessageCall") ||
        ZMEBoolSelector(entity, "isMessageMultimedia")) {
        return NO;
    }

    NSString *raw = ZMERawEntityMessage(entity);
    return ZMEValidText(raw);
}

#pragma mark - Persistent Store (Application Support/ZolaCN/EditedMessages.plist)

static NSURL *ZMEStoreFileURL(void) {
    NSURL *base = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                                          inDomains:NSUserDomainMask] firstObject];
    NSURL *folder = [base URLByAppendingPathComponent:@"ZolaCN" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:folder
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:nil];
    return [folder URLByAppendingPathComponent:@"EditedMessages.plist"];
}

static void ZMEEnsureStoreLoadedLocked(void) {
    if (!ZMETrackedEntities) {
        ZMETrackedEntities = [NSHashTable weakObjectsHashTable];
    }
    if (ZMEEditedMap) return;

    ZMEEditedMap = [NSMutableDictionary dictionary];
    NSURL *url = ZMEStoreFileURL();
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (!data.length) return;

    id plist = [NSPropertyListSerialization propertyListWithData:data
                                                         options:NSPropertyListImmutable
                                                          format:nil
                                                           error:nil];
    if (![plist isKindOfClass:[NSDictionary class]]) return;

    [(NSDictionary *)plist enumerateKeysAndObjectsUsingBlock:^(id key, id obj, __unused BOOL *stop) {
        if (![key isKindOfClass:[NSString class]] || !((NSString *)key).length) return;
        if ([obj isKindOfClass:[NSDictionary class]]) {
            NSString *edited = ZMEStringValue(obj[ZMEEntryEditedKey]);
            NSString *orig = ZMEStringValue(obj[ZMEEntryOrigKey]);
            if (edited.length) {
                NSMutableDictionary *entry = [NSMutableDictionary dictionary];
                entry[ZMEEntryEditedKey] = edited;
                if (orig) entry[ZMEEntryOrigKey] = orig;
                ZMEEditedMap[key] = [entry copy];
            }
        } else if ([obj isKindOfClass:[NSString class]] && ((NSString *)obj).length) {
            ZMEEditedMap[key] = @{ ZMEEntryEditedKey: obj };
        }
    }];
}

static void ZMEPersistStoreLocked(void) {
    NSDictionary *snapshot = [ZMEEditedMap copy];
    NSURL *url = ZMEStoreFileURL();
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:snapshot
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:nil];
    if (data) {
        [data writeToURL:url atomically:YES];
    }
}

static NSDictionary<NSString *, NSString *> *ZMEEntryForKey(NSString *key) {
    if (!key.length) return nil;
    os_unfair_lock_lock(&ZMEStoreLock);
    ZMEEnsureStoreLoadedLocked();
    NSDictionary<NSString *, NSString *> *entry = ZMEEditedMap[key];
    os_unfair_lock_unlock(&ZMEStoreLock);
    return entry;
}

static void ZMETrackEntity(id entity) {
    if (!entity) return;
    os_unfair_lock_lock(&ZMEStoreLock);
    ZMEEnsureStoreLoadedLocked();
    [ZMETrackedEntities addObject:entity];
    os_unfair_lock_unlock(&ZMEStoreLock);
}

static void ZMESaveEditForKey(NSString *key, NSString *originalText, NSString *editedText) {
    if (!key.length || !editedText.length) return;
    os_unfair_lock_lock(&ZMEStoreLock);
    ZMEEnsureStoreLoadedLocked();
    NSDictionary<NSString *, NSString *> *existing = ZMEEditedMap[key];
    NSString *preservedOrig = existing[ZMEEntryOrigKey] ?: originalText;

    if (preservedOrig && [editedText isEqualToString:preservedOrig]) {
        [ZMEEditedMap removeObjectForKey:key];
    } else {
        NSMutableDictionary *entry = [NSMutableDictionary dictionary];
        entry[ZMEEntryEditedKey] = editedText;
        if (preservedOrig) {
            entry[ZMEEntryOrigKey] = preservedOrig;
        }
        ZMEEditedMap[key] = [entry copy];
    }
    ZMEPersistStoreLocked();
    os_unfair_lock_unlock(&ZMEStoreLock);
}

static NSString *ZMERemoveEditAndGetOriginalForKey(NSString *key) {
    if (!key.length) return nil;
    os_unfair_lock_lock(&ZMEStoreLock);
    ZMEEnsureStoreLoadedLocked();
    NSDictionary<NSString *, NSString *> *existing = ZMEEditedMap[key];
    NSString *orig = existing[ZMEEntryOrigKey];
    [ZMEEditedMap removeObjectForKey:key];
    ZMEPersistStoreLocked();
    os_unfair_lock_unlock(&ZMEStoreLock);
    return orig;
}

static void ZMEApplyHydrationIfNeeded(id entity) {
    if (!entity) return;
    NSString *key = ZMEKeyForChatEntity(entity);
    if (!key.length) return;

    NSDictionary<NSString *, NSString *> *entry = ZMEEntryForKey(key);
    if (!entry) return;

    ZMETrackEntity(entity);
    if (!ZMEIsEnabled()) return;

    NSString *edited = entry[ZMEEntryEditedKey];
    if (!edited.length) return;

    NSString *current = ZMERawEntityMessage(entity);
    if (![current isEqualToString:edited]) {
        ZMEWriteEntityMessageAndResetCaches(entity, edited);
    }
}

#pragma mark - Public Settings API

BOOL ZMEIsEnabled(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:ZMEEnabledDefaultsKey] == nil) {
        return YES;
    }
    return [defaults boolForKey:ZMEEnabledDefaultsKey];
}

void ZMESetEnabled(BOOL enabled) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:enabled forKey:ZMEEnabledDefaultsKey];
    [defaults synchronize];

    // Live-sync tracked in-memory ChatEntity instances so toggling feels instant
    NSArray *entities = nil;
    NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *snapshot = nil;
    os_unfair_lock_lock(&ZMEStoreLock);
    ZMEEnsureStoreLoadedLocked();
    entities = ZMETrackedEntities.allObjects;
    snapshot = [ZMEEditedMap copy];
    os_unfair_lock_unlock(&ZMEStoreLock);

    for (id entity in entities) {
        NSString *key = ZMEKeyForChatEntity(entity);
        NSDictionary<NSString *, NSString *> *entry = key ? snapshot[key] : nil;
        if (!entry) continue;
        NSString *target = enabled ? entry[ZMEEntryEditedKey] : entry[ZMEEntryOrigKey];
        if (target.length) {
            ZMEWriteEntityMessageAndResetCaches(entity, target);
        }
    }
}

NSUInteger ZMEEditedMessageCount(void) {
    os_unfair_lock_lock(&ZMEStoreLock);
    ZMEEnsureStoreLoadedLocked();
    NSUInteger count = ZMEEditedMap.count;
    os_unfair_lock_unlock(&ZMEStoreLock);
    return count;
}

NSUInteger ZMEClearAllEdits(void) {
    NSArray *entities = nil;
    NSDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *oldSnapshot = nil;

    os_unfair_lock_lock(&ZMEStoreLock);
    ZMEEnsureStoreLoadedLocked();
    oldSnapshot = [ZMEEditedMap copy];
    entities = ZMETrackedEntities.allObjects;
    [ZMEEditedMap removeAllObjects];
    ZMEPersistStoreLocked();
    os_unfair_lock_unlock(&ZMEStoreLock);

    // Restore live in-memory ChatEntity objects back to their original text immediately
    for (id entity in entities) {
        NSString *key = ZMEKeyForChatEntity(entity);
        NSDictionary<NSString *, NSString *> *entry = key ? oldSnapshot[key] : nil;
        NSString *orig = entry[ZMEEntryOrigKey];
        if (orig.length) {
            ZMEWriteEntityMessageAndResetCaches(entity, orig);
        }
    }

    return oldSnapshot.count;
}

#pragma mark - Clown Emoji Icon Renderer

static UIImage *ZMEClownIconImage(CGSize targetSize) {
    static NSCache<NSString *, UIImage *> *iconCache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        iconCache = [NSCache new];
    });

    CGFloat w = targetSize.width;
    CGFloat h = targetSize.height;
    if (w < 18.0 || w > 40.0) w = 24.0;
    if (h < 18.0 || h > 40.0) h = 24.0;
    CGFloat side = MAX(w, h);

    NSString *cacheKey = [NSString stringWithFormat:@"%.1fx%.1f", w, h];
    UIImage *cached = [iconCache objectForKey:cacheKey];
    if (cached) return cached;

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = NO;
    fmt.scale = [UIScreen mainScreen].scale;

    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(w, h) format:fmt];
    UIImage *img = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *ctx) {
        NSString *emoji = @"🤡";
        UIFont *font = [UIFont systemFontOfSize:floor(side * 0.86)];
        NSDictionary *attrs = @{ NSFontAttributeName: font };
        CGSize textSize = [emoji sizeWithAttributes:attrs];
        CGRect drawRect = CGRectMake((w - textSize.width) * 0.5,
                                     (h - textSize.height) * 0.5,
                                     textSize.width,
                                     textSize.height);
        [emoji drawInRect:drawRect withAttributes:attrs];
    }];

    UIImage *original = [img imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    if (original) {
        [iconCache setObject:original forKey:cacheKey];
    }
    return original;
}

#pragma mark - Bubble Layout Recalculation & UI Refresh

static UIViewController *ZMEFindChatViewController(UIView *sourceView, id fallbackDelegate) {
    Class baseChatCls = NSClassFromString(@"BaseChatTVC");
    UIResponder *responder = sourceView;
    while (responder) {
        if (baseChatCls && [responder isKindOfClass:baseChatCls]) {
            return (UIViewController *)responder;
        }
        responder = responder.nextResponder;
    }

    if (fallbackDelegate && baseChatCls && [fallbackDelegate isKindOfClass:baseChatCls]) {
        return (UIViewController *)fallbackDelegate;
    }

    // Walk up to any presenting UIViewController if BaseChatTVC wasn't found
    responder = sourceView;
    while (responder) {
        if ([responder isKindOfClass:[UIViewController class]]) {
            return (UIViewController *)responder;
        }
        responder = responder.nextResponder;
    }
    return nil;
}

static UIViewController *ZMETopPresenter(UIViewController *preferred) {
    UIViewController *vc = preferred;
    if (!vc) {
        UIWindow *window = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            if (ws.activationState == UISceneActivationStateForegroundActive) {
                for (UIWindow *candidate in ws.windows) {
                    if (candidate.isKeyWindow) {
                        window = candidate;
                        break;
                    }
                }
            }
            if (window) break;
        }
        vc = window.rootViewController;
    }
    while (vc.presentedViewController) {
        vc = vc.presentedViewController;
    }
    return vc;
}

static void ZMERefreshMessageUI(id chatEntity, id talkItem, NSString *targetText, UIViewController *chatVC) {
    if (!chatEntity) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *msgId = ZMEStringValue(ZMEIdSelector(chatEntity, "messageId"));
        id dataSource = ZMEIdSelector(chatVC, "dataSource");
        id processor = ZMEIdSelector(chatVC, "dataSourceProcessor");

        id dsItem = nil;
        if (dataSource && msgId.length) {
            SEL findSel = sel_registerName("findItemByMessageId:keepGroupItem:");
            if ([dataSource respondsToSelector:findSel]) {
                dsItem = ((id (*)(id, SEL, id, BOOL))objc_msgSend)(dataSource, findSel, msgId, NO);
            }
        }

        id dsEntity = ZMEIdSelector(dsItem, "chatEntity");
        if (dsEntity && dsEntity != chatEntity && targetText.length) {
            ZMETrackEntity(dsEntity);
            ZMEWriteEntityMessageAndResetCaches(dsEntity, targetText);
        }

        // Primary path: Zalo's native item-replacement pipeline via ZXChatDataSourceProcessor.
        // Rebuilds MessageTableItem from ChatEntity (NIHTMLParser + CSCPrimaryText + initConstantData
        // + bubble grouping + height recalculation) and atomically applies the diffable snapshot.
        SEL updateReplaceSel = sel_registerName("updateContentMessgageByReplaceItemWithMessageId:");
        SEL applySnapSel = sel_registerName("applySnapshot:animatingDifferences:");
        if (processor && dataSource && msgId.length &&
            [processor respondsToSelector:updateReplaceSel] &&
            [dataSource respondsToSelector:applySnapSel]) {
            id snapshot = ((id (*)(id, SEL, id))objc_msgSend)(processor, updateReplaceSel, msgId);
            if (snapshot) {
                ((void (*)(id, SEL, id, BOOL))objc_msgSend)(dataSource, applySnapSel, snapshot, NO);
                return;
            }
        }

        // Fallback path (e.g. detail view): rebuild NIHTMLParser natively without nil-ing ivars
        id targetItem = dsItem ?: talkItem;
        if (targetItem) {
            NSString *displayText = nil;
            Class msgItemCls = NSClassFromString(@"MessageTableItem");
            SEL displaySel = sel_registerName("displayMessageForChatEntity:");
            if (msgItemCls && [msgItemCls respondsToSelector:displaySel]) {
                displayText = ZMEStringValue(((id (*)(id, SEL, id))objc_msgSend)(msgItemCls, displaySel, chatEntity));
            }
            if (!displayText.length) {
                displayText = targetText ?: ZMERawEntityMessage(chatEntity);
            }

            ZMEVoidIdSelector(targetItem, "updateBeforeReloadWithChat:", chatEntity);
            SEL createParserSel = sel_registerName("createParserForMessageItemWithText:allowParseAll:");
            if (displayText.length && [targetItem respondsToSelector:createParserSel]) {
                ((void (*)(id, SEL, id, BOOL))objc_msgSend)(targetItem, createParserSel, displayText, NO);
                ZMEVoidNoArgSelector(targetItem, "parseMessageFontIfNeed");
            }
            ZMEVoidNoArgSelector(targetItem, "parseHTMLParser");
        }

        if (!chatVC) return;

        SEL reloadChatsSel = sel_registerName("reloadChats:");
        SEL reloadTableSel = sel_registerName("reloadTableView");
        if ([chatVC respondsToSelector:reloadChatsSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(chatVC, reloadChatsSel, @[ chatEntity ]);
        } else if ([chatVC respondsToSelector:reloadTableSel]) {
            ((void (*)(id, SEL))objc_msgSend)(chatVC, reloadTableSel);
        }
    });
}

#pragma mark - Clown Edit Sheet UI

@interface ZMEEditViewController : UIViewController
@property (nonatomic, copy) NSString *initialText;
@property (nonatomic, copy) NSString *originalTextIfEdited;
@property (nonatomic, copy) void (^onSave)(NSString *newText);
@property (nonatomic, copy) void (^onRestore)(void);
@end

@implementation ZMEEditViewController {
    UITextView *_textView;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.title = [NSString stringWithFormat:@"🤡 %@", ZMELocalized(@"小丑", @"Chú hề", @"Clown")];

    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:ZMELocalized(@"取消", @"Hủy", @"Cancel")
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(didTapCancel)];

    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:ZMELocalized(@"保存", @"Lưu", @"Save")
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(didTapSave)];

    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:safe.topAnchor constant:16.0],
        [stack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16.0],
        [stack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16.0],
    ]];

    UITextView *tv = [UITextView new];
    tv.text = self.initialText ?: @"";
    tv.font = [UIFont systemFontOfSize:16.0];
    tv.textColor = [UIColor labelColor];
    tv.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    tv.layer.cornerRadius = 12.0;
    tv.layer.masksToBounds = YES;
    tv.textContainerInset = UIEdgeInsetsMake(12.0, 10.0, 12.0, 10.0);
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    [tv.heightAnchor constraintEqualToConstant:150.0].active = YES;
    [stack addArrangedSubview:tv];
    _textView = tv;

    if (self.originalTextIfEdited.length > 0) {
        UILabel *origLabel = [UILabel new];
        origLabel.numberOfLines = 2;
        origLabel.font = [UIFont systemFontOfSize:13.0];
        origLabel.textColor = [UIColor secondaryLabelColor];
        origLabel.text = [NSString stringWithFormat:@"%@%@",
                          ZMELocalized(@"原文：", @"Bản gốc: ", @"Original: "),
                          self.originalTextIfEdited];
        [stack addArrangedSubview:origLabel];

        UIButton *restoreBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        [restoreBtn setTitle:ZMELocalized(@"恢复原文", @"Khôi phục bản gốc", @"Restore Original")
                    forState:UIControlStateNormal];
        restoreBtn.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
        [restoreBtn setTitleColor:[UIColor systemOrangeColor] forState:UIControlStateNormal];
        restoreBtn.backgroundColor = [[UIColor systemOrangeColor] colorWithAlphaComponent:0.12];
        restoreBtn.layer.cornerRadius = 10.0;
        restoreBtn.translatesAutoresizingMaskIntoConstraints = NO;
        [restoreBtn.heightAnchor constraintEqualToConstant:44.0].active = YES;
        [restoreBtn addTarget:self action:@selector(didTapRestore) forControlEvents:UIControlEventTouchUpInside];
        [stack addArrangedSubview:restoreBtn];
    }

    UILabel *hint = [UILabel new];
    hint.numberOfLines = 0;
    hint.font = [UIFont systemFontOfSize:12.0];
    hint.textColor = [UIColor tertiaryLabelColor];
    hint.text = ZMELocalized(
        @"仅修改本地显示内容，不会发送到对方设备，重启后仍保持生效。",
        @"Chỉ sửa nội dung hiển thị cục bộ, không gửi đến thiết bị khác, vẫn giữ sau khi khởi động lại.",
        @"Modifies local display only. Not sent to other devices; persists after restart."
    );
    [stack addArrangedSubview:hint];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [_textView becomeFirstResponder];
}

- (void)didTapCancel {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)didTapSave {
    NSString *newText = _textView.text ?: @"";
    if (!newText.length) {
        return;
    }
    void (^callback)(NSString *) = self.onSave;
    [self dismissViewControllerAnimated:YES completion:^{
        if (callback) callback(newText);
    }];
}

- (void)didTapRestore {
    void (^callback)(void) = self.onRestore;
    [self dismissViewControllerAnimated:YES completion:^{
        if (callback) callback();
    }];
}

@end

static void ZMEPresentEditor(id chatEntity, id talkItem, UIViewController *chatVC) {
    if (!chatEntity) return;
    NSString *msgKey = ZMEKeyForChatEntity(chatEntity);
    if (!msgKey.length) return;

    NSDictionary<NSString *, NSString *> *existing = ZMEEntryForKey(msgKey);
    NSString *currentRaw = ZMERawEntityMessage(chatEntity);
    NSString *currentDisplayed = existing[ZMEEntryEditedKey] ?: currentRaw ?: @"";
    NSString *trueOriginal = existing[ZMEEntryOrigKey] ?: currentRaw;

    UIViewController *presenter = ZMETopPresenter(chatVC);
    if (!presenter) return;

    ZMEEditViewController *editor = [ZMEEditViewController new];
    editor.initialText = currentDisplayed;
    editor.originalTextIfEdited = existing ? existing[ZMEEntryOrigKey] : nil;

    editor.onSave = ^(NSString *newText) {
        ZMETrackEntity(chatEntity);
        ZMESaveEditForKey(msgKey, trueOriginal, newText);
        ZMEWriteEntityMessageAndResetCaches(chatEntity, newText);
        ZMERefreshMessageUI(chatEntity, talkItem, newText, chatVC);
    };

    editor.onRestore = ^{
        NSString *orig = ZMERemoveEditAndGetOriginalForKey(msgKey);
        if (!orig.length) orig = trueOriginal;
        if (orig.length) {
            ZMEWriteEntityMessageAndResetCaches(chatEntity, orig);
            ZMERefreshMessageUI(chatEntity, talkItem, orig, chatVC);
        }
    };

    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:editor];
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *sheet = nav.sheetPresentationController;
        if (sheet) {
            sheet.detents = @[
                [UISheetPresentationControllerDetent mediumDetent],
                [UISheetPresentationControllerDetent largeDetent]
            ];
            sheet.prefersGrabberVisible = YES;
        }
    }
    [presenter presentViewController:nav animated:YES completion:nil];
}

#pragma mark - Hook Implementations

static id ZMEHookChatEntityMessage(id self, SEL _cmd) {
    NSString *raw = ZMEOrigChatEntityMessage ? ZMEStringValue(ZMEOrigChatEntityMessage(self, _cmd)) : nil;

    os_unfair_lock_lock(&ZMEStoreLock);
    BOOL hasAny = (ZMEEditedMap.count > 0);
    os_unfair_lock_unlock(&ZMEStoreLock);
    if (!hasAny) return raw;

    NSString *key = ZMEKeyForChatEntity(self);
    if (!key.length) return raw;

    NSDictionary<NSString *, NSString *> *entry = ZMEEntryForKey(key);
    if (!entry) return raw;

    if (ZMEIsEnabled()) {
        NSString *edited = entry[ZMEEntryEditedKey];
        return edited.length ? edited : raw;
    } else {
        NSString *orig = entry[ZMEEntryOrigKey];
        if (orig.length && raw && [raw isEqualToString:entry[ZMEEntryEditedKey]]) {
            return orig;
        }
        return raw;
    }
}

static void ZMEHookParseDBDict(id self, SEL _cmd, id dict) {
    if (ZMEOrigParseDBDict) {
        ZMEOrigParseDBDict(self, _cmd, dict);
    }
    ZMEApplyHydrationIfNeeded(self);
}

static id ZMEHookConvertCMessage(id self, SEL _cmd, id cMessage) {
    id entity = ZMEOrigConvertCMessage ? ZMEOrigConvertCMessage(self, _cmd, cMessage) : nil;
    if (entity) {
        ZMEApplyHydrationIfNeeded(entity);
    }
    return entity;
}

static id ZMEHookParseContextViewModels(id self, SEL _cmd, id actions, id chat) {
    id result = ZMEOrigParseContextViewModels ? ZMEOrigParseContextViewModels(self, _cmd, actions, chat) : nil;
    if (!ZMEIsEnabled()) return result;
    if (![result isKindOfClass:[NSArray class]]) return result;
    if (!ZMEIsEditableTextChatEntity(chat)) return result;

    NSArray *models = (NSArray *)result;
    for (id item in models) {
        if (ZMEInt64Selector(item, "menuType") == ZMEMenuTypeClown) {
            return result;
        }
    }

    Class vmCls = NSClassFromString(@"ContextMenuViewModel");
    if (!vmCls) return result;

    id clownVM = [[vmCls alloc] init];
    if (!clownVM) return result;

    CGSize iconSize = CGSizeMake(24.0, 24.0);
    id templateVM = models.firstObject;
    if (templateVM) {
        id nativeIcon = ZMEIdSelector(templateVM, "iconImage");
        if ([nativeIcon isKindOfClass:[UIImage class]]) {
            CGSize sz = ((UIImage *)nativeIcon).size;
            if (sz.width >= 16.0 && sz.height >= 16.0) {
                iconSize = sz;
            }
        }
        id textColor = ZMEIdSelector(templateVM, "textColor");
        id disabledTextColor = ZMEIdSelector(templateVM, "disabledTextColor");
        if (textColor) ZMEVoidIdSelector(clownVM, "setTextColor:", textColor);
        if (disabledTextColor) ZMEVoidIdSelector(clownVM, "setDisabledTextColor:", disabledTextColor);

        SEL topPadSel = sel_registerName("topTextPadding");
        SEL setTopPadSel = sel_registerName("setTopTextPadding:");
        if ([templateVM respondsToSelector:topPadSel] && [clownVM respondsToSelector:setTopPadSel]) {
            double pad = ((double (*)(id, SEL))objc_msgSend)(templateVM, topPadSel);
            ((void (*)(id, SEL, double))objc_msgSend)(clownVM, setTopPadSel, pad);
        }
    }

    UIImage *clownImage = ZMEClownIconImage(iconSize);
    ZMEVoidIdSelector(clownVM, "setText:", ZMELocalized(@"小丑", @"Chú hề", @"Clown"));
    ZMEVoidIdSelector(clownVM, "setIconImage:", clownImage);
    // Keep iconColor nil so ZDSImage won't tint the full-color clown emoji
    ZMEVoidIdSelector(clownVM, "setIconColor:", nil);
    ZMEVoidIdSelector(clownVM, "setDisabledIconColor:", nil);
    ZMEVoidIdSelector(clownVM, "setAccessibilityIdentifier:", @"zola_clown_edit_msg");

    SEL setTypeSel = sel_registerName("setMenuType:");
    if ([clownVM respondsToSelector:setTypeSel]) {
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(clownVM, setTypeSel, ZMEMenuTypeClown);
    }

    NSMutableArray *mutable = [models mutableCopy];
    [mutable addObject:clownVM];
    return [mutable copy];
}

static void ZMEHookConfigContextCell(id self, SEL _cmd, id model, id indexPath) {
    if (ZMEOrigConfigContextCell) {
        ZMEOrigConfigContextCell(self, _cmd, model, indexPath);
    }
    if (!model) return;
    if (ZMEInt64Selector(model, "menuType") != ZMEMenuTypeClown) return;

    id iconBtn = ZMEIdSelector(self, "iconButton");
    if ([iconBtn isKindOfClass:[UIButton class]]) {
        UIButton *btn = (UIButton *)iconBtn;
        id rawImg = ZMEIdSelector(model, "iconImage");
        UIImage *img = [rawImg isKindOfClass:[UIImage class]]
            ? [(UIImage *)rawImg imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal]
            : ZMEClownIconImage(CGSizeMake(24.0, 24.0));
        [btn setImage:img forState:UIControlStateNormal];
        [btn setImage:img forState:UIControlStateHighlighted];
        btn.imageView.contentMode = UIViewContentModeScaleAspectFit;
    }
}

static void ZMEHookDidTapItemType(id self, SEL _cmd, id contextMenuView, NSInteger itemType) {
    if (itemType != ZMEMenuTypeClown) {
        if (ZMEOrigDidTapItemType) {
            ZMEOrigDidTapItemType(self, _cmd, contextMenuView, itemType);
        }
        return;
    }

    id chatEntity = ZMEIdSelector(self, "chatEntity") ?: ZMESafeValueForKey(contextMenuView, @"_chatEntity");
    id talkItem = ZMEIdSelector(self, "longpressItem")
        ?: ZMEIdSelector(self, "item")
        ?: ZMESafeValueForKey(contextMenuView, @"_nodeModel");
    id btnDelegate = ZMEIdSelector(self, "delegate");
    UIViewController *chatVC = ZMEFindChatViewController([self isKindOfClass:[UIView class]] ? (UIView *)self : nil, btnDelegate);

    void (^openEditor)(void) = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            ZMEPresentEditor(chatEntity, talkItem, chatVC);
        });
    };

    SEL hideSel = sel_registerName("hideWithCompletion:animation:");
    if (contextMenuView && [contextMenuView respondsToSelector:hideSel]) {
        ((void (*)(id, SEL, void (^)(void), BOOL))objc_msgSend)(contextMenuView, hideSel, openEditor, YES);
    } else {
        if ([contextMenuView isKindOfClass:[UIView class]]) {
            [(UIView *)contextMenuView removeFromSuperview];
        }
        openEditor();
    }
}

#pragma mark - Pure objc/runtime Swizzle Helper

static BOOL ZMESwizzleInstance(Class cls, SEL sel, IMP replacement, IMP *outOrig) {
    if (!cls || !sel || !replacement) return NO;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    IMP orig = method_getImplementation(m);
    if (orig == replacement) return YES;
    if (outOrig) *outOrig = orig;
    method_setImplementation(m, replacement);
    return YES;
}

static BOOL ZMESwizzleClass(Class cls, SEL sel, IMP replacement, IMP *outOrig) {
    if (!cls || !sel || !replacement) return NO;
    Class meta = object_getClass(cls);
    Method m = class_getClassMethod(cls, sel);
    if (!m || !meta) return NO;
    IMP orig = method_getImplementation(m);
    if (orig == replacement) return YES;
    if (outOrig) *outOrig = orig;
    method_setImplementation(m, replacement);
    return YES;
}

#pragma mark - Module Install

void ZMEInstall(void) {
    if (ZMEInstalled) return;

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:ZMEEnabledDefaultsKey] == nil) {
        [defaults setBool:YES forKey:ZMEEnabledDefaultsKey];
    }

    Class chatEntityCls = NSClassFromString(@"ChatEntity");
    Class menuHelperCls = NSClassFromString(@"ContextMenuHelper");
    Class menuBtnCls = NSClassFromString(@"MenuButton");

    if (!chatEntityCls || !menuHelperCls || !menuBtnCls) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            ZMEInstall();
        });
        return;
    }

    os_unfair_lock_lock(&ZMEStoreLock);
    ZMEEnsureStoreLoadedLocked();
    os_unfair_lock_unlock(&ZMEStoreLock);

    ZMESwizzleInstance(chatEntityCls,
                       @selector(message),
                       (IMP)ZMEHookChatEntityMessage,
                       (IMP *)&ZMEOrigChatEntityMessage);

    ZMESwizzleInstance(chatEntityCls,
                       sel_registerName("_parseDBPropertiesFromDBDict:"),
                       (IMP)ZMEHookParseDBDict,
                       (IMP *)&ZMEOrigParseDBDict);

    Class chatDataMgrCls = NSClassFromString(@"ChatDataManager");
    if (chatDataMgrCls) {
        ZMESwizzleInstance(chatDataMgrCls,
                           sel_registerName("convertToChatEntityFromCMessage:"),
                           (IMP)ZMEHookConvertCMessage,
                           (IMP *)&ZMEOrigConvertCMessage);
    }

    ZMESwizzleClass(menuHelperCls,
                    sel_registerName("parseToContextViewModels:chat:"),
                    (IMP)ZMEHookParseContextViewModels,
                    (IMP *)&ZMEOrigParseContextViewModels);

    ZMESwizzleInstance(menuBtnCls,
                       sel_registerName("contextMenuView:didTapAtItemType:"),
                       (IMP)ZMEHookDidTapItemType,
                       (IMP *)&ZMEOrigDidTapItemType);

    Class menuCellCls = NSClassFromString(@"ContextMenuCollectionViewCell");
    if (menuCellCls) {
        ZMESwizzleInstance(menuCellCls,
                           sel_registerName("configCell:atIndexPath:"),
                           (IMP)ZMEHookConfigContextCell,
                           (IMP *)&ZMEOrigConfigContextCell);
    }

    ZMEInstalled = YES;
    NSLog(@"[ZolaRK][MsgEditor] installed (%lu saved edits)", (unsigned long)ZMEEditedMessageCount());
}
