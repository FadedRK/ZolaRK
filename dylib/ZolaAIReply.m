#import "ZolaAIReply.h"
#import <Security/Security.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/lock.h>

static NSString * const ZAIRLanguageKey = @"ZolaAntiRecallInterfaceLanguage";
static NSString * const ZAIRKeychainService = @"com.zolark.aireply.apikey";
static NSString * const ZAIRTestPromptText = @"你好，请简单介绍一下你自己。";
static NSTimeInterval const ZAIRBootGraceSeconds = 5.0;
static NSTimeInterval const ZAIRMaxMessageAgeSeconds = 60.0;
static NSTimeInterval const ZAIRDefaultDebounceSeconds = 3.0;
static NSUInteger const ZAIRMaxDedupIds = 500;

#pragma mark - Global Runtime State

static os_unfair_lock ZAIRStateLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary *ZAIRConfig = nil;
static NSMutableOrderedSet<NSString *> *ZAIRProcessedMsgIds = nil;
static NSMutableDictionary<NSString *, dispatch_block_t> *ZAIRPendingTimers = nil;
static NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *ZAIRPendingTexts = nil;
static NSMutableDictionary<NSString *, NSNumber *> *ZAIRPendingGroupFlags = nil;
static NSMutableSet<NSString *> *ZAIRInFlightThreads = nil;
static NSTimeInterval ZAIRBootTimestamp = 0;
static BOOL ZAIRInstalled = NO;
static NSString *ZAIRLastEventStatus = nil;

static void (*ZAIROrigInsertIncomingMsg)(id, SEL, id, id) = NULL;
static void (*ZAIROrigAddChat)(id, SEL, id, id, BOOL, NSInteger, id, id) = NULL;
static void (*ZAIROrigAddChats)(id, SEL, id, id, BOOL, NSInteger, id, id) = NULL;

static void ZAIRRecordStatus(NSString *msg) {
    if (!msg.length) return;
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fmt = [NSDateFormatter new];
        fmt.dateFormat = @"HH:mm:ss";
    });
    NSString *line = [NSString stringWithFormat:@"[%@] %@", [fmt stringFromDate:[NSDate date]], msg];
    os_unfair_lock_lock(&ZAIRStateLock);
    ZAIRLastEventStatus = line;
    os_unfair_lock_unlock(&ZAIRStateLock);
    NSLog(@"[ZolaRK][AIReply] %@", line);
}

static NSString *ZAIRGetLastStatus(void) {
    os_unfair_lock_lock(&ZAIRStateLock);
    NSString *copy = [ZAIRLastEventStatus copy];
    os_unfair_lock_unlock(&ZAIRStateLock);
    return copy;
}

#pragma mark - Localization Helpers

static NSString *ZAIRLang(void) {
    NSString *lang = [[NSUserDefaults standardUserDefaults] stringForKey:ZAIRLanguageKey];
    if ([lang isEqualToString:@"vi"] || [lang isEqualToString:@"en"]) return lang;
    return @"zh";
}

static NSString *ZAIRText(NSString *zh, NSString *vi, NSString *en) {
    NSString *lang = ZAIRLang();
    if ([lang isEqualToString:@"vi"]) return vi;
    if ([lang isEqualToString:@"en"]) return en;
    return zh;
}

#pragma mark - Safe ObjC Runtime Helpers

static id ZAIRSafeKVC(id obj, NSString *key) {
    if (!obj || !key.length) return nil;
    @try {
        return [obj valueForKey:key];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

static NSString *ZAIRStringVal(id val) {
    if (!val || val == [NSNull null]) return nil;
    if ([val isKindOfClass:[NSString class]]) return (NSString *)val;
    if ([val respondsToSelector:@selector(stringValue)]) {
        @try {
            return [val stringValue];
        } @catch (__unused NSException *e) {
            return nil;
        }
    }
    return nil;
}

static BOOL ZAIRBoolSel(id obj, const char *selName) {
    if (!obj) return NO;
    SEL sel = sel_registerName(selName);
    if (![obj respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
}

static NSUInteger ZAIRUIntSel(id obj, const char *selName) {
    if (!obj) return 0;
    SEL sel = sel_registerName(selName);
    if (![obj respondsToSelector:sel]) return 0;
    return ((NSUInteger (*)(id, SEL))objc_msgSend)(obj, sel);
}

static double ZAIRDoubleSel(id obj, const char *selName) {
    if (!obj) return 0.0;
    SEL sel = sel_registerName(selName);
    if (![obj respondsToSelector:sel]) return 0.0;
    return ((double (*)(id, SEL))objc_msgSend)(obj, sel);
}

static id ZAIRIdSel(id obj, const char *selName) {
    if (!obj) return nil;
    SEL sel = sel_registerName(selName);
    if (![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static double ZAIRNormalizeTimestamp(double rawTs) {
    if (rawTs > 100000000000.0) {
        return rawTs / 1000.0;
    }
    return rawTs;
}

static NSString *ZAIRMessageIdString(id chat) {
    if (!chat) return nil;
    id midObj = ZAIRIdSel(chat, "messageId");
    if (midObj) {
        NSString *s = ZAIRStringVal(midObj);
        if (s.length) return s;
        NSString *ck = ZAIRStringVal(ZAIRIdSel(midObj, "composeKey"));
        if (ck.length) return ck;
    }
    NSString *gid = ZAIRStringVal(ZAIRIdSel(chat, "globalIdStr"));
    if (gid.length && ![gid isEqualToString:@"0"]) return gid;
    NSString *cid = ZAIRStringVal(ZAIRIdSel(chat, "clientIdStr"));
    if (cid.length && ![cid isEqualToString:@"0"]) return cid;

    SEL gidSel = sel_registerName("globalId");
    SEL cidSel = sel_registerName("clientId");
    long long g = [chat respondsToSelector:gidSel] ? ((long long (*)(id, SEL))objc_msgSend)(chat, gidSel) : 0;
    long long c = [chat respondsToSelector:cidSel] ? ((long long (*)(id, SEL))objc_msgSend)(chat, cidSel) : 0;
    if (g != 0 || c != 0) {
        return [NSString stringWithFormat:@"%lld_%lld", g, c];
    }
    return nil;
}

#pragma mark - Keychain Storage (API Keys Never Written to Plist)

static NSMutableDictionary *ZAIRKeychainBaseQuery(NSString *providerId) {
    return [@{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: ZAIRKeychainService,
        (__bridge id)kSecAttrAccount: providerId ?: @"",
    } mutableCopy];
}

static BOOL ZAIRKeychainSaveKey(NSString *providerId, NSString *apiKey) {
    if (!providerId.length) return NO;
    NSString *trimmed = [apiKey stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSMutableDictionary *query = ZAIRKeychainBaseQuery(providerId);
    SecItemDelete((__bridge CFDictionaryRef)query);
    if (!trimmed.length) return YES;

    NSData *keyData = [trimmed dataUsingEncoding:NSUTF8StringEncoding];
    query[(__bridge id)kSecValueData] = keyData;
    query[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlock;
    OSStatus status = SecItemAdd((__bridge CFDictionaryRef)query, NULL);
    return (status == errSecSuccess);
}

static NSString *ZAIRKeychainLoadKey(NSString *providerId) {
    if (!providerId.length) return nil;
    NSMutableDictionary *query = ZAIRKeychainBaseQuery(providerId);
    query[(__bridge id)kSecReturnData] = @YES;
    query[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;

    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status != errSecSuccess || !result) return nil;

    NSData *data = (__bridge_transfer NSData *)result;
    if (![data isKindOfClass:[NSData class]] || !data.length) return nil;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static BOOL ZAIRKeychainHasKey(NSString *providerId) {
    return ZAIRKeychainLoadKey(providerId).length > 0;
}

static void ZAIRKeychainDeleteKey(NSString *providerId) {
    if (!providerId.length) return;
    SecItemDelete((__bridge CFDictionaryRef)ZAIRKeychainBaseQuery(providerId));
}

#pragma mark - Config Persistence (Application Support/ZolaCN/AIReplyConfig.plist)

static NSURL *ZAIRConfigFileURL(void) {
    NSURL *base = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                                          inDomains:NSUserDomainMask] firstObject];
    NSURL *folder = [base URLByAppendingPathComponent:@"ZolaCN" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:folder
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:nil];
    return [folder URLByAppendingPathComponent:@"AIReplyConfig.plist"];
}

static NSString *ZAIRDefaultSystemPrompt(void) {
    return @"你的名字是 A Hai(阿海)。请像日常聊天机器人一样简短回复，每次控制在 1～2 句话内（尽量不超过 50 字），语气保持温柔、自然、亲切，不要长篇大论，不要使用 Markdown 格式或列表。对方使用什么语言就用对应语言回复。严禁提及、推测或泄露任何其他对话内容或他人隐私，仅根据当前这一段对话作答。";
}

static NSMutableDictionary *ZAIRDefaultConfig(void) {
    return [@{
        @"enabled": @NO,
        @"singleChatEnabled": @YES,
        @"friendMode": @(0),              // 0 = Whitelist (safe default: empty whitelist replies to nobody)
        @"whitelistFriends": [NSMutableArray array],
        @"groupChatEnabled": @NO,
        @"groupOnlyWhenMentioned": @YES,
        @"contextEnabled": @YES,
        @"contextCount": @(8),
        @"contextWindowMinutes": @(30),
        @"debounceSeconds": @(ZAIRDefaultDebounceSeconds),
        @"systemPrompt": ZAIRDefaultSystemPrompt(),
        @"activeProviderId": @"",
        @"providers": [NSMutableArray array],
    } mutableCopy];
}

static void ZAIREnsureConfigLoadedLocked(void) {
    if (!ZAIRProcessedMsgIds) ZAIRProcessedMsgIds = [NSMutableOrderedSet orderedSet];
    if (!ZAIRPendingTimers) ZAIRPendingTimers = [NSMutableDictionary dictionary];
    if (!ZAIRPendingTexts) ZAIRPendingTexts = [NSMutableDictionary dictionary];
    if (!ZAIRPendingGroupFlags) ZAIRPendingGroupFlags = [NSMutableDictionary dictionary];
    if (!ZAIRInFlightThreads) ZAIRInFlightThreads = [NSMutableSet set];
    if (ZAIRConfig) return;

    ZAIRConfig = ZAIRDefaultConfig();
    NSData *data = [NSData dataWithContentsOfURL:ZAIRConfigFileURL()];
    if (!data.length) return;

    id plist = [NSPropertyListSerialization propertyListWithData:data
                                                         options:NSPropertyListMutableContainersAndLeaves
                                                          format:nil
                                                           error:nil];
    if (![plist isKindOfClass:[NSDictionary class]]) return;

    NSDictionary *loaded = (NSDictionary *)plist;
    for (NSString *k in loaded) {
        ZAIRConfig[k] = loaded[k];
    }
    if (![ZAIRConfig[@"providers"] isKindOfClass:[NSMutableArray class]]) {
        ZAIRConfig[@"providers"] = [NSMutableArray arrayWithArray:([ZAIRConfig[@"providers"] isKindOfClass:[NSArray class]] ? ZAIRConfig[@"providers"] : @[])];
    }
    if (![ZAIRConfig[@"whitelistFriends"] isKindOfClass:[NSMutableArray class]]) {
        ZAIRConfig[@"whitelistFriends"] = [NSMutableArray arrayWithArray:([ZAIRConfig[@"whitelistFriends"] isKindOfClass:[NSArray class]] ? ZAIRConfig[@"whitelistFriends"] : @[])];
    }
}

static void ZAIRPersistConfigLocked(void) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:ZAIRConfig
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:nil];
    if (data) {
        [data writeToURL:ZAIRConfigFileURL() atomically:YES];
    }
}

static id ZAIRGetConfigValue(NSString *key) {
    os_unfair_lock_lock(&ZAIRStateLock);
    ZAIREnsureConfigLoadedLocked();
    id val = ZAIRConfig[key];
    id copyVal = [val respondsToSelector:@selector(copy)] ? [val copy] : val;
    os_unfair_lock_unlock(&ZAIRStateLock);
    return copyVal;
}

static void ZAIRSetConfigValue(NSString *key, id val) {
    os_unfair_lock_lock(&ZAIRStateLock);
    ZAIREnsureConfigLoadedLocked();
    if (val) {
        ZAIRConfig[key] = val;
    } else {
        [ZAIRConfig removeObjectForKey:key];
    }
    ZAIRPersistConfigLocked();
    os_unfair_lock_unlock(&ZAIRStateLock);
}

BOOL ZAIRIsEnabled(void) {
    return [ZAIRGetConfigValue(@"enabled") boolValue];
}

static NSArray<NSDictionary *> *ZAIRProvidersSnapshot(void) {
    os_unfair_lock_lock(&ZAIRStateLock);
    ZAIREnsureConfigLoadedLocked();
    NSMutableArray<NSDictionary *> *res = [NSMutableArray array];
    for (id item in ZAIRConfig[@"providers"]) {
        if ([item isKindOfClass:[NSDictionary class]]) {
            [res addObject:[item copy]];
        }
    }
    os_unfair_lock_unlock(&ZAIRStateLock);
    return res;
}

static void ZAIRUpsertProvider(NSDictionary *providerDict, NSString *newApiKeyOrNil) {
    NSString *pid = ZAIRStringVal(providerDict[@"id"]);
    if (!pid.length) return;

    BOOL updatedKey = (newApiKeyOrNil && [newApiKeyOrNil stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].length > 0);
    if (updatedKey) {
        ZAIRKeychainSaveKey(pid, newApiKeyOrNil);
    }

    os_unfair_lock_lock(&ZAIRStateLock);
    ZAIREnsureConfigLoadedLocked();
    NSMutableArray *providers = ZAIRConfig[@"providers"];
    NSMutableDictionary *mutable = [providerDict mutableCopy];
    if (updatedKey) {
        mutable[@"authPaused"] = @NO;
        mutable[@"lastError"] = @"";
    }

    NSInteger existingIdx = NSNotFound;
    for (NSInteger i = 0; i < (NSInteger)providers.count; i++) {
        if ([ZAIRStringVal(providers[i][@"id"]) isEqualToString:pid]) {
            existingIdx = i;
            break;
        }
    }
    if (existingIdx != NSNotFound) {
        providers[existingIdx] = mutable;
    } else {
        [providers addObject:mutable];
    }

    NSString *activeId = ZAIRStringVal(ZAIRConfig[@"activeProviderId"]);
    if (!activeId.length) {
        ZAIRConfig[@"activeProviderId"] = pid;
    }
    ZAIRPersistConfigLocked();
    os_unfair_lock_unlock(&ZAIRStateLock);
}

static void ZAIRDeleteProvider(NSString *providerId) {
    if (!providerId.length) return;
    ZAIRKeychainDeleteKey(providerId);

    os_unfair_lock_lock(&ZAIRStateLock);
    ZAIREnsureConfigLoadedLocked();
    NSMutableArray *providers = ZAIRConfig[@"providers"];
    for (NSInteger i = (NSInteger)providers.count - 1; i >= 0; i--) {
        if ([ZAIRStringVal(providers[i][@"id"]) isEqualToString:providerId]) {
            [providers removeObjectAtIndex:i];
        }
    }
    if ([ZAIRStringVal(ZAIRConfig[@"activeProviderId"]) isEqualToString:providerId]) {
        ZAIRConfig[@"activeProviderId"] = providers.count > 0 ? (ZAIRStringVal(providers[0][@"id"]) ?: @"") : @"";
    }
    ZAIRPersistConfigLocked();
    os_unfair_lock_unlock(&ZAIRStateLock);
}

static void ZAIRUpdateProviderStatus(NSString *providerId, NSNumber *authPausedOrNil, NSString *lastError) {
    if (!providerId.length) return;
    os_unfair_lock_lock(&ZAIRStateLock);
    ZAIREnsureConfigLoadedLocked();
    NSMutableArray *providers = ZAIRConfig[@"providers"];
    for (NSInteger i = 0; i < (NSInteger)providers.count; i++) {
        if ([ZAIRStringVal(providers[i][@"id"]) isEqualToString:providerId]) {
            NSMutableDictionary *m = [providers[i] mutableCopy];
            if (authPausedOrNil != nil) {
                m[@"authPaused"] = authPausedOrNil;
            }
            m[@"lastError"] = lastError ?: @"";
            providers[i] = m;
            ZAIRPersistConfigLocked();
            break;
        }
    }
    os_unfair_lock_unlock(&ZAIRStateLock);
}

#pragma mark - URL Normalization & OpenAI-Compatible Client

static NSURL *ZAIRCompletionsURLFromBase(NSString *rawURL) {
    NSString *s = [rawURL stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!s.length) return nil;
    if (![s hasPrefix:@"http://"] && ![s hasPrefix:@"https://"]) {
        s = [@"https://" stringByAppendingString:s];
    }
    while ([s hasSuffix:@"/"]) {
        s = [s substringToIndex:s.length - 1];
    }

    NSString *lower = s.lowercaseString;
    if ([lower hasSuffix:@"/chat/completions"]) {
        return [NSURL URLWithString:s];
    }
    if ([lower hasSuffix:@"/v1"] || [lower hasSuffix:@"/v1beta"] ||
        [lower hasSuffix:@"/v2"] || [lower hasSuffix:@"/v3"] || [lower hasSuffix:@"/v4"]) {
        return [NSURL URLWithString:[s stringByAppendingString:@"/chat/completions"]];
    }
    return [NSURL URLWithString:[s stringByAppendingString:@"/v1/chat/completions"]];
}

typedef void (^ZAIRCompletionHandler)(NSString * _Nullable replyText, NSInteger httpStatus, NSString * _Nullable errorMsg, NSTimeInterval elapsedSec);

static void ZAIRRequestSingleProvider(NSDictionary *provider,
                                      NSArray<NSDictionary *> *messages,
                                      ZAIRCompletionHandler completion) {
    CFTimeInterval start = CACurrentMediaTime();
    NSString *pid = ZAIRStringVal(provider[@"id"]);
    NSString *baseURL = ZAIRStringVal(provider[@"baseURL"]);
    NSString *model = ZAIRStringVal(provider[@"model"]);
    NSString *apiKey = ZAIRKeychainLoadKey(pid);

    NSURL *endpoint = ZAIRCompletionsURLFromBase(baseURL);
    if (!endpoint) {
        if (completion) completion(nil, 0, ZAIRText(@"API 地址无效", @"URL API không hợp lệ", @"Invalid API URL"), 0);
        return;
    }
    if (!model.length) {
        if (completion) completion(nil, 0, ZAIRText(@"模型名称为空", @"Tên mô hình trống", @"Model name is empty"), 0);
        return;
    }
    if (!apiKey.length) {
        if (completion) completion(nil, 401, ZAIRText(@"未配置 API 密钥", @"Chưa cấu hình API Key", @"API Key not configured"), 0);
        return;
    }

    NSDictionary *body = @{
        @"model": model,
        @"messages": messages ?: @[],
        @"stream": @NO,
    };
    NSError *jsonErr = nil;
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:&jsonErr];
    if (!bodyData) {
        if (completion) completion(nil, 0, jsonErr.localizedDescription ?: @"JSON encode failed", 0);
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:endpoint];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 25.0;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:[NSString stringWithFormat:@"Bearer %@", apiKey] forHTTPHeaderField:@"Authorization"];
    req.HTTPBody = bodyData;

    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSTimeInterval elapsed = CACurrentMediaTime() - start;
        NSInteger statusCode = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;

        if (error) {
            if (completion) completion(nil, statusCode, error.localizedDescription ?: @"Network error", elapsed);
            return;
        }

        id parsed = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;

        if (statusCode < 200 || statusCode >= 300) {
            NSString *serverMsg = nil;
            if ([parsed isKindOfClass:[NSDictionary class]]) {
                id errObj = parsed[@"error"];
                if ([errObj isKindOfClass:[NSDictionary class]]) {
                    serverMsg = ZAIRStringVal(errObj[@"message"]);
                } else {
                    serverMsg = ZAIRStringVal(errObj) ?: ZAIRStringVal(parsed[@"message"]);
                }
            }
            if (!serverMsg.length && data.length) {
                NSString *raw = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                if (raw.length > 180) raw = [[raw substringToIndex:180] stringByAppendingString:@"..."];
                serverMsg = raw;
            }
            NSString *errDesc = serverMsg.length
                ? [NSString stringWithFormat:@"HTTP %ld: %@", (long)statusCode, serverMsg]
                : [NSString stringWithFormat:@"HTTP %ld", (long)statusCode];
            if (completion) completion(nil, statusCode, errDesc, elapsed);
            return;
        }

        NSString *content = nil;
        if ([parsed isKindOfClass:[NSDictionary class]]) {
            NSArray *choices = parsed[@"choices"];
            if ([choices isKindOfClass:[NSArray class]] && choices.count > 0) {
                NSDictionary *first = choices[0];
                NSDictionary *msg = [first isKindOfClass:[NSDictionary class]] ? first[@"message"] : nil;
                content = [msg isKindOfClass:[NSDictionary class]] ? ZAIRStringVal(msg[@"content"]) : nil;
            }
        }
        content = [content stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!content.length) {
            if (completion) completion(nil, statusCode, ZAIRText(@"接口返回内容为空", @"Phản hồi AI trống", @"Empty AI response"), elapsed);
            return;
        }
        if (completion) completion(content, statusCode, nil, elapsed);
    }];
    [task resume];
}

static NSArray<NSDictionary *> *ZAIROrderedFailoverProviders(void) {
    NSArray<NSDictionary *> *all = ZAIRProvidersSnapshot();
    NSString *activeId = ZAIRStringVal(ZAIRGetConfigValue(@"activeProviderId"));
    NSMutableArray<NSDictionary *> *ordered = [NSMutableArray array];

    // Put active provider first if eligible
    for (NSDictionary *p in all) {
        if (![p[@"enabled"] boolValue] || [p[@"authPaused"] boolValue]) continue;
        if ([ZAIRStringVal(p[@"id"]) isEqualToString:activeId]) {
            [ordered addObject:p];
            break;
        }
    }
    // Append remaining enabled & non-auth-paused providers in list order
    for (NSDictionary *p in all) {
        if (![p[@"enabled"] boolValue] || [p[@"authPaused"] boolValue]) continue;
        if ([ZAIRStringVal(p[@"id"]) isEqualToString:activeId]) continue;
        [ordered addObject:p];
    }
    return ordered;
}

static void ZAIRRequestWithFailover(NSArray<NSDictionary *> *providers,
                                    NSUInteger index,
                                    NSArray<NSDictionary *> *messages,
                                    void (^completion)(NSString * _Nullable replyText)) {
    if (index >= providers.count) {
        if (completion) completion(nil);
        return;
    }

    NSDictionary *provider = providers[index];
    NSString *pid = ZAIRStringVal(provider[@"id"]);

    ZAIRRequestSingleProvider(provider, messages, ^(NSString *replyText, NSInteger httpStatus, NSString *errorMsg, __unused NSTimeInterval elapsedSec) {
        if (replyText.length) {
            ZAIRUpdateProviderStatus(pid, @NO, @"");
            if (completion) completion(replyText);
            return;
        }

        if (httpStatus == 401 || httpStatus == 403) {
            NSString *pausedErr = [NSString stringWithFormat:@"%@ (%@)",
                                   ZAIRText(@"鉴权失败已暂停", @"Tạm dừng do lỗi xác thực", @"Auth failed (paused)"),
                                   errorMsg ?: @"401/403"];
            ZAIRUpdateProviderStatus(pid, @YES, pausedErr);
            NSLog(@"[ZolaRK][AIReply] provider %@ auth paused: %@", provider[@"name"], errorMsg);
        } else {
            ZAIRUpdateProviderStatus(pid, nil, errorMsg ?: @"Request failed");
            NSLog(@"[ZolaRK][AIReply] provider %@ failed (%@), failing over...", provider[@"name"], errorMsg);
        }

        ZAIRRequestWithFailover(providers, index + 1, messages, completion);
    });
}

#pragma mark - Zalo Native Bridges (Contacts, Context, Silent Background Send)

static NSString *ZAIRSenderDisplayName(id chat, NSString *groupId) {
    NSString *fuid = ZAIRStringVal(ZAIRIdSel(chat, "fuid"));
    if (groupId.length && fuid.length) {
        Class groupMgrCls = NSClassFromString(@"GroupFlowManager");
        id groupMgr = ZAIRIdSel(groupMgrCls, "sharedGroupFlowManager");
        SEL sel = sel_registerName("getDisplayNameOfMemberId:inGroupId:haveInfo:");
        if (groupMgr && [groupMgr respondsToSelector:sel]) {
            NSString *name = ZAIRStringVal(((id (*)(id, SEL, id, id, id))objc_msgSend)(groupMgr, sel, fuid, groupId, nil));
            if (name.length) return name;
        }
    }
    NSString *dn = ZAIRStringVal(ZAIRIdSel(chat, "displayname"));
    return dn.length ? dn : (fuid ?: @"User");
}

static BOOL ZAIRIsPlainTextChatEntity(id chat) {
    if (!chat) return NO;
    if (ZAIRUIntSel(chat, "mediatype") != 0) return NO;
    if (ZAIRBoolSel(chat, "isMessageUndoOrDelete") ||
        ZAIRBoolSel(chat, "isPhotoType") ||
        ZAIRBoolSel(chat, "isVideoType") ||
        ZAIRBoolSel(chat, "isVoiceType") ||
        ZAIRBoolSel(chat, "isFileType") ||
        ZAIRBoolSel(chat, "isStickerMessage") ||
        ZAIRBoolSel(chat, "isGifPhotoType") ||
        ZAIRBoolSel(chat, "isDoodleType") ||
        ZAIRBoolSel(chat, "isMessageCall") ||
        ZAIRBoolSel(chat, "isMessageMultimedia")) {
        return NO;
    }
    NSString *msg = ZAIRStringVal(ZAIRIdSel(chat, "message"));
    return [msg stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].length > 0;
}

static void ZAIRLoadContextMessages(NSString *threadId,
                                    BOOL isGroup,
                                    NSString *mergedUserText,
                                    void (^completion)(NSArray<NSDictionary *> *messages)) {
    BOOL ctxEnabled = [ZAIRGetConfigValue(@"contextEnabled") boolValue];
    NSInteger ctxCount = [ZAIRGetConfigValue(@"contextCount") integerValue];
    NSInteger ctxMinutes = [ZAIRGetConfigValue(@"contextWindowMinutes") integerValue];

    if (!ctxEnabled || ctxCount <= 0) {
        NSArray *fallback = mergedUserText.length ? @[ @{ @"role": @"user", @"content": mergedUserText } ] : @[];
        if (completion) completion(fallback);
        return;
    }

    id convModel = nil;
    Class dataFlowCls = NSClassFromString(@"ChatDataFlow");
    id dataFlow = ZAIRIdSel(dataFlowCls, "sharedChatDataFlow");
    SEL getConvSel = sel_registerName("getConversationModelByThreadId:withType:");
    NSUInteger convType = isGroup ? 1 : 0;

    if (dataFlow && [dataFlow respondsToSelector:getConvSel]) {
        convModel = ((id (*)(id, SEL, id, NSUInteger))objc_msgSend)(dataFlow, getConvSel, threadId, convType);
    }
    if (!convModel) {
        Class chatMgrCls = NSClassFromString(@"ChatDataManager");
        id chatMgr = ZAIRIdSel(chatMgrCls, "sharedChatDataManager");
        if (chatMgr && [chatMgr respondsToSelector:getConvSel]) {
            convModel = ((id (*)(id, SEL, id, NSUInteger))objc_msgSend)(chatMgr, getConvSel, threadId, convType);
        }
    }

    if (!convModel) {
        NSArray *fallback = mergedUserText.length ? @[ @{ @"role": @"user", @"content": mergedUserText } ] : @[];
        if (completion) completion(fallback);
        return;
    }

    dispatch_group_t group = dispatch_group_create();
    NSMutableArray *collected = [NSMutableArray array];
    __block os_unfair_lock collectLock = OS_UNFAIR_LOCK_INIT;

    // 1. Load newest from ZDB via ChatDatabasePlugin
    id dbPlugin = ZAIRIdSel(convModel, "databasePlugin");
    SEL dbLoadSel = sel_registerName("loadNewestMessagesWithNumbLoad:failure:success:");
    if (dbPlugin && [dbPlugin respondsToSelector:dbLoadSel]) {
        NSInteger fetchN = MIN(MAX(ctxCount * 3, 12), 60);
        dispatch_group_enter(group);
        __block BOOL dbDone = NO;
        void (^finishDB)(NSArray *) = ^(NSArray *chats) {
            os_unfair_lock_lock(&collectLock);
            if (!dbDone) {
                dbDone = YES;
                if ([chats isKindOfClass:[NSArray class]]) {
                    [collected addObjectsFromArray:chats];
                }
                os_unfair_lock_unlock(&collectLock);
                dispatch_group_leave(group);
            } else {
                os_unfair_lock_unlock(&collectLock);
            }
        };
        ((void (*)(id, SEL, NSInteger, void (^)(id), void (^)(id)))objc_msgSend)(
            dbPlugin, dbLoadSel, fetchN,
            ^(__unused id err) { finishDB(nil); },
            ^(id res) { finishDB([res isKindOfClass:[NSArray class]] ? res : nil); }
        );
    }

    // 2. Also merge live in-memory messages via ConversationModel
    SEL memLoadSel = sel_registerName("getAllChatsInMemWithCompletion:");
    if ([convModel respondsToSelector:memLoadSel]) {
        dispatch_group_enter(group);
        __block BOOL memDone = NO;
        void (^finishMem)(NSArray *) = ^(NSArray *chats) {
            os_unfair_lock_lock(&collectLock);
            if (!memDone) {
                memDone = YES;
                if ([chats isKindOfClass:[NSArray class]]) {
                    [collected addObjectsFromArray:chats];
                }
                os_unfair_lock_unlock(&collectLock);
                dispatch_group_leave(group);
            } else {
                os_unfair_lock_unlock(&collectLock);
            }
        };
        ((void (*)(id, SEL, void (^)(id)))objc_msgSend)(
            convModel, memLoadSel,
            ^(id res) { finishMem([res isKindOfClass:[NSArray class]] ? res : nil); }
        );
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)));

        NSArray *snapshot = nil;
        os_unfair_lock_lock(&collectLock);
        snapshot = [collected copy];
        os_unfair_lock_unlock(&collectLock);

        // Deduplicate by messageId and filter valid plain text strictly belonging to current threadId
        double nowSec = [[NSDate date] timeIntervalSince1970];
        NSMutableDictionary<NSString *, id> *unique = [NSMutableDictionary dictionary];
        for (id chat in snapshot) {
            if (!ZAIRIsPlainTextChatEntity(chat)) continue;

            // Hard isolation guard: never allow any message from another conversation or mismatched chat type
            BOOL chatIsGroup = ZAIRBoolSel(chat, "isGroup") || ZAIRBoolSel(chat, "getIsGroup") || (ZAIRUIntSel(chat, "_messagetype") == 1);
            if (chatIsGroup != isGroup) continue;
            NSString *chatTid = ZAIRStringVal(ZAIRIdSel(chat, "getThreadId"));
            if (chatTid.length) {
                if (![chatTid isEqualToString:threadId]) continue;
            } else {
                NSString *cfuid = ZAIRStringVal(ZAIRIdSel(chat, "fuid"));
                NSString *ctuid = ZAIRStringVal(ZAIRIdSel(chat, "tuid"));
                if (![cfuid isEqualToString:threadId] && ![ctuid isEqualToString:threadId]) continue;
            }

            NSString *mid = ZAIRMessageIdString(chat);
            if (!mid.length) continue;
            if (ctxMinutes > 0) {
                double ts = ZAIRNormalizeTimestamp(ZAIRDoubleSel(chat, "ts"));
                if (ts > 0 && (nowSec - ts) > (double)ctxMinutes * 60.0) continue;
            }
            unique[mid] = chat;
        }

        NSArray *sorted = [unique.allValues sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
            double ta = ZAIRNormalizeTimestamp(ZAIRDoubleSel(a, "ts"));
            double tb = ZAIRNormalizeTimestamp(ZAIRDoubleSel(b, "ts"));
            if (ta < tb) return NSOrderedAscending;
            if (ta > tb) return NSOrderedDescending;
            return NSOrderedSame;
        }];

        NSInteger startIdx = MAX(0, (NSInteger)sorted.count - ctxCount);
        NSMutableArray<NSDictionary *> *apiMessages = [NSMutableArray array];
        for (NSInteger i = startIdx; i < (NSInteger)sorted.count; i++) {
            id chat = sorted[i];
            BOOL mine = ZAIRBoolSel(chat, "isFromOwner");
            NSString *text = [ZAIRStringVal(ZAIRIdSel(chat, "message")) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (!text.length) continue;

            NSString *content = text;
            if (isGroup && !mine) {
                content = [NSString stringWithFormat:@"[%@]: %@", ZAIRSenderDisplayName(chat, threadId), text];
            }
            [apiMessages addObject:@{
                @"role": mine ? @"assistant" : @"user",
                @"content": content,
            }];
        }

        // Ensure latest incoming merged user text is present at the tail
        NSDictionary *last = apiMessages.lastObject;
        if (mergedUserText.length &&
            (!last || ![last[@"role"] isEqualToString:@"user"] || ![last[@"content"] containsString:mergedUserText])) {
            [apiMessages addObject:@{
                @"role": @"user",
                @"content": mergedUserText,
            }];
        }

        if (completion) completion([apiMessages copy]);
    });
}

static void ZAIRMarkMessageIdProcessed(NSString *msgId) {
    if (!msgId.length) return;
    os_unfair_lock_lock(&ZAIRStateLock);
    ZAIREnsureConfigLoadedLocked();
    [ZAIRProcessedMsgIds addObject:msgId];
    while (ZAIRProcessedMsgIds.count > ZAIRMaxDedupIds) {
        [ZAIRProcessedMsgIds removeObjectAtIndex:0];
    }
    os_unfair_lock_unlock(&ZAIRStateLock);
}

static BOOL ZAIRCheckAndMarkMessageId(NSString *msgId) {
    if (!msgId.length) return NO;
    os_unfair_lock_lock(&ZAIRStateLock);
    ZAIREnsureConfigLoadedLocked();
    BOOL already = [ZAIRProcessedMsgIds containsObject:msgId];
    if (!already) {
        [ZAIRProcessedMsgIds addObject:msgId];
        while (ZAIRProcessedMsgIds.count > ZAIRMaxDedupIds) {
            [ZAIRProcessedMsgIds removeObjectAtIndex:0];
        }
    }
    os_unfair_lock_unlock(&ZAIRStateLock);
    return !already;
}

static void ZAIRSendSilentReplyOnMainThread(NSString *replyText, NSString *threadId, BOOL isGroup) {
    if (!replyText.length || !threadId.length) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        Class sendHelperCls = NSClassFromString(@"ChatSendHelper");
        SEL createTextsSel = sel_registerName("createTextChatEntitiesWithText:andMentionInfo:threadId:isSendToGroup:");
        SEL sendManySel = sel_registerName("sendLocalMessages:");
        SEL sendOneSel = sel_registerName("sendLocalMessage:needUpload:");

        if (sendHelperCls &&
            [sendHelperCls respondsToSelector:createTextsSel] &&
            [sendHelperCls respondsToSelector:sendManySel]) {
            id entitiesObj = ((id (*)(id, SEL, id, id, id, BOOL))objc_msgSend)(
                sendHelperCls, createTextsSel, replyText, nil, threadId, isGroup
            );
            if ([entitiesObj isKindOfClass:[NSArray class]] && ((NSArray *)entitiesObj).count > 0) {
                for (id e in (NSArray *)entitiesObj) {
                    ZAIRMarkMessageIdProcessed(ZAIRMessageIdString(e));
                }
                ((void (*)(id, SEL, id))objc_msgSend)(sendHelperCls, sendManySel, entitiesObj);
                ZAIRRecordStatus([NSString stringWithFormat:@"已回复 %@ (%lu字)", threadId, (unsigned long)replyText.length]);
                return;
            }
        }

        // Fallback via ChatDataManager +createLocalChatChatWithMessage:...
        Class chatMgrCls = NSClassFromString(@"ChatDataManager");
        SEL createOneSel = sel_registerName("createLocalChatChatWithMessage:withMediaType:withClientIdIfNeed:toUserId:isGroupChat:referenceSrc:");
        if (chatMgrCls && sendHelperCls &&
            [chatMgrCls respondsToSelector:createOneSel] &&
            [sendHelperCls respondsToSelector:sendOneSel]) {
            id entity = ((id (*)(id, SEL, id, int, id, id, BOOL, NSInteger))objc_msgSend)(
                chatMgrCls, createOneSel, replyText, 0, nil, threadId, isGroup, 0
            );
            if (entity) {
                ZAIRMarkMessageIdProcessed(ZAIRMessageIdString(entity));
                ((void (*)(id, SEL, id, BOOL))objc_msgSend)(sendHelperCls, sendOneSel, entity, NO);
                ZAIRRecordStatus([NSString stringWithFormat:@"已回复(fallback) %@ (%lu字)", threadId, (unsigned long)replyText.length]);
            } else {
                ZAIRRecordStatus([NSString stringWithFormat:@"发送失败：创建消息对象为空 (%@)", threadId]);
            }
        } else {
            ZAIRRecordStatus(@"发送失败：未找到 ChatSendHelper 方法");
        }
    });
}

#pragma mark - 5-Layer Anti-False-Trigger Gate & Debounced Pipeline

static BOOL ZAIRIsThreadAllowed(NSString *threadId, BOOL isGroup, BOOL isMentionMe) {
    if (!threadId.length) return NO;

    if (isGroup) {
        if (![ZAIRGetConfigValue(@"groupChatEnabled") boolValue]) return NO;
        BOOL onlyMention = [ZAIRGetConfigValue(@"groupOnlyWhenMentioned") boolValue];
        if (onlyMention && !isMentionMe) return NO;
        return YES;
    }

    if (![ZAIRGetConfigValue(@"singleChatEnabled") boolValue]) return NO;

    // Safe default: Whitelist mode (friendMode == 0), empty whitelist replies to NOBODY
    NSArray<NSString *> *whitelist = ZAIRGetConfigValue(@"whitelistFriends");
    if (![whitelist isKindOfClass:[NSArray class]] || whitelist.count == 0) {
        return NO;
    }
    return [whitelist containsObject:threadId];
}

static void ZAIRDispatchPendingThread(NSString *threadId) {
    NSString *mergedText = nil;
    BOOL isGroup = NO;

    os_unfair_lock_lock(&ZAIRStateLock);
    ZAIREnsureConfigLoadedLocked();
    [ZAIRPendingTimers removeObjectForKey:threadId];

    if ([ZAIRInFlightThreads containsObject:threadId]) {
        os_unfair_lock_unlock(&ZAIRStateLock);
        return;
    }

    NSMutableArray<NSString *> *texts = ZAIRPendingTexts[threadId];
    if (texts.count > 0) {
        mergedText = [texts componentsJoinedByString:@"\n"];
        [ZAIRPendingTexts removeObjectForKey:threadId];
    }
    isGroup = [ZAIRPendingGroupFlags[threadId] boolValue];
    [ZAIRPendingGroupFlags removeObjectForKey:threadId];

    if (!mergedText.length) {
        os_unfair_lock_unlock(&ZAIRStateLock);
        return;
    }
    [ZAIRInFlightThreads addObject:threadId];
    os_unfair_lock_unlock(&ZAIRStateLock);

    NSArray<NSDictionary *> *providers = ZAIROrderedFailoverProviders();
    if (providers.count == 0) {
        os_unfair_lock_lock(&ZAIRStateLock);
        [ZAIRInFlightThreads removeObject:threadId];
        os_unfair_lock_unlock(&ZAIRStateLock);
        return;
    }

    ZAIRLoadContextMessages(threadId, isGroup, mergedText, ^(NSArray<NSDictionary *> *messages) {
        if (!messages.count) {
            os_unfair_lock_lock(&ZAIRStateLock);
            [ZAIRInFlightThreads removeObject:threadId];
            os_unfair_lock_unlock(&ZAIRStateLock);
            return;
        }

        NSString *sysPrompt = [ZAIRStringVal(ZAIRGetConfigValue(@"systemPrompt")) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!sysPrompt.length) {
            sysPrompt = ZAIRDefaultSystemPrompt();
        }
        NSMutableArray<NSDictionary *> *requestMessages = [NSMutableArray arrayWithCapacity:messages.count + 1];
        [requestMessages addObject:@{ @"role": @"system", @"content": sysPrompt }];
        [requestMessages addObjectsFromArray:messages];

        ZAIRRequestWithFailover(providers, 0, requestMessages, ^(NSString *replyText) {
            if (replyText.length) {
                ZAIRSendSilentReplyOnMainThread(replyText, threadId, isGroup);
            } else {
                ZAIRRecordStatus([NSString stringWithFormat:@"请求失败：无可用回复 (%@)", threadId]);
            }
            os_unfair_lock_lock(&ZAIRStateLock);
            [ZAIRInFlightThreads removeObject:threadId];
            os_unfair_lock_unlock(&ZAIRStateLock);
        });
    });
}

static void ZAIRHandleIncomingChatEntity(id chat) {
    if (!chat || !ZAIRIsEnabled()) return;

    // Layer 1: Cold-start / pullOffline (first 15s only) / offline-sync / 60s age
    NSTimeInterval uptime = CACurrentMediaTime() - ZAIRBootTimestamp;
    if (uptime < ZAIRBootGraceSeconds) return;

    if (uptime < 15.0) {
        Class chatMgrCls = NSClassFromString(@"ChatDataManager");
        id chatMgr = ZAIRIdSel(chatMgrCls, "sharedChatDataManager");
        if (chatMgr && [chatMgr respondsToSelector:sel_registerName("isPullOfflineReady")]) {
            if (!ZAIRBoolSel(chatMgr, "isPullOfflineReady")) return;
        }
    }

    if (ZAIRBoolSel(chat, "_isOffline") || ZAIRBoolSel(chat, "isOffline") || ZAIRBoolSel(chat, "_isColdStart")) {
        return;
    }

    double msgTs = ZAIRNormalizeTimestamp(ZAIRDoubleSel(chat, "ts"));
    double nowSec = [[NSDate date] timeIntervalSince1970];
    if (msgTs > 0 && fabs(nowSec - msgTs) > ZAIRMaxMessageAgeSeconds) {
        return;
    }

    // Layer 2: Filter self-sent / OA / recalled
    if (ZAIRBoolSel(chat, "isFromOwner") || ZAIRBoolSel(chat, "isFromOA") || ZAIRBoolSel(chat, "isMessageUndoOrDelete")) {
        return;
    }
    NSString *fuid = ZAIRStringVal(ZAIRIdSel(chat, "fuid"));
    NSString *myUid = ZAIRStringVal(ZAIRIdSel(chat, "userid"));
    if (fuid.length && myUid.length && [fuid isEqualToString:myUid]) {
        return;
    }

    // Layer 3: Plain text only
    if (!ZAIRIsPlainTextChatEntity(chat)) return;

    // Layer 4: Thread & scope & whitelist check
    BOOL isGroup = ZAIRBoolSel(chat, "isGroup") || ZAIRBoolSel(chat, "getIsGroup") || (ZAIRUIntSel(chat, "_messagetype") == 1);
    NSString *threadId = ZAIRStringVal(ZAIRIdSel(chat, "getThreadId"));
    if (!threadId.length) {
        threadId = isGroup ? ZAIRStringVal(ZAIRIdSel(chat, "tuid")) : fuid;
    }
    BOOL isMentionMe = ZAIRBoolSel(chat, "isMentionMe");
    if (!ZAIRIsThreadAllowed(threadId, isGroup, isMentionMe)) {
        if (!isGroup && threadId.length) {
            ZAIRRecordStatus([NSString stringWithFormat:@"未触发：单聊 %@ 不在白名单", threadId]);
        }
        return;
    }

    // Layer 5: messageId dedup (ChatEntity.messageId is a MessageId object, extract composeKey / globalIdStr / clientIdStr)
    NSString *msgId = ZAIRMessageIdString(chat);
    if (!ZAIRCheckAndMarkMessageId(msgId)) return;

    NSString *text = [ZAIRStringVal(ZAIRIdSel(chat, "message")) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!text.length) return;
    if (isGroup) {
        text = [NSString stringWithFormat:@"[%@]: %@", ZAIRSenderDisplayName(chat, threadId), text];
    }

    ZAIRRecordStatus([NSString stringWithFormat:@"收到 %@ 新消息，准备调用 AI...", threadId]);

    NSTimeInterval delay = [ZAIRGetConfigValue(@"debounceSeconds") doubleValue];
    if (delay < 0.5) delay = 0.5;

    os_unfair_lock_lock(&ZAIRStateLock);
    ZAIREnsureConfigLoadedLocked();
    dispatch_block_t prev = ZAIRPendingTimers[threadId];
    if (prev) dispatch_block_cancel(prev);

    NSMutableArray<NSString *> *buf = ZAIRPendingTexts[threadId];
    if (!buf) {
        buf = [NSMutableArray array];
        ZAIRPendingTexts[threadId] = buf;
    }
    [buf addObject:text];
    ZAIRPendingGroupFlags[threadId] = @(isGroup);

    NSString *tidCopy = [threadId copy];
    dispatch_block_t block = dispatch_block_create(0, ^{
        ZAIRDispatchPendingThread(tidCopy);
    });
    ZAIRPendingTimers[threadId] = block;
    os_unfair_lock_unlock(&ZAIRStateLock);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
                   block);
}

#pragma mark - Hook Implementation

static void ZAIRHookInsertIncomingMsg(id self, SEL _cmd, id messages, id completion) {
    if (ZAIROrigInsertIncomingMsg) {
        ZAIROrigInsertIncomingMsg(self, _cmd, messages, completion);
    }

    if (!messages || !ZAIRIsEnabled()) return;

    if ([messages isKindOfClass:[NSArray class]]) {
        for (id chat in (NSArray *)messages) {
            ZAIRHandleIncomingChatEntity(chat);
        }
    } else {
        ZAIRHandleIncomingChatEntity(messages);
    }
}

static void ZAIRHookAddChat(id self, SEL _cmd, id chat, id userId, BOOL willAlert, NSInteger fromSrc, id successBlock, id failureBlock) {
    if (ZAIROrigAddChat) {
        ZAIROrigAddChat(self, _cmd, chat, userId, willAlert, fromSrc, successBlock, failureBlock);
    }
    if (chat && ZAIRIsEnabled()) {
        ZAIRHandleIncomingChatEntity(chat);
    }
}

static void ZAIRHookAddChats(id self, SEL _cmd, id chats, id userId, BOOL willAlert, NSInteger fromSrc, id successBlock, id failureBlock) {
    if (ZAIROrigAddChats) {
        ZAIROrigAddChats(self, _cmd, chats, userId, willAlert, fromSrc, successBlock, failureBlock);
    }
    if (!chats || !ZAIRIsEnabled()) return;
    if ([chats isKindOfClass:[NSArray class]]) {
        for (id chat in (NSArray *)chats) {
            ZAIRHandleIncomingChatEntity(chat);
        }
    } else {
        ZAIRHandleIncomingChatEntity(chats);
    }
}

#pragma mark - Friend Contact Fetcher (FriendFlowManager + InboxDataManager)

@interface ZAIRContactEntry : NSObject
@property (nonatomic, copy) NSString *uid;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *subtitle;
@end

@implementation ZAIRContactEntry
@end

static NSArray<ZAIRContactEntry *> *ZAIRLoadAllFriendsAndRecentUsers(void) {
    NSMutableDictionary<NSString *, ZAIRContactEntry *> *byUid = [NSMutableDictionary dictionary];
    NSString *myUid = nil;

    // 1. Primary: FriendFlowManager (merge sorted non-blocked array + non-blocked dictionary so it works even before opening Contacts tab)
    Class friendMgrCls = NSClassFromString(@"FriendFlowManager");
    id friendMgr = ZAIRIdSel(friendMgrCls, "sharedFriendFlowManager");
    NSMutableArray *buddies = [NSMutableArray array];
    if (friendMgr) {
        id sorted = ZAIRIdSel(friendMgr, "nonBlockedFriendSortedArray");
        if ([sorted isKindOfClass:[NSArray class]] && ((NSArray *)sorted).count > 0) {
            [buddies addObjectsFromArray:(NSArray *)sorted];
        }
        id nonBlockedDict = ZAIRIdSel(friendMgr, "copyNonBlockedFriendsDictionary");
        if ([nonBlockedDict isKindOfClass:[NSDictionary class]] && ((NSDictionary *)nonBlockedDict).count > 0) {
            [buddies addObjectsFromArray:[(NSDictionary *)nonBlockedDict allValues]];
        }
        if (buddies.count == 0) {
            id fallbackArr = ZAIRIdSel(friendMgr, "copySortedNonBlockedFriendsArray");
            if (![fallbackArr isKindOfClass:[NSArray class]] || ((NSArray *)fallbackArr).count == 0) {
                fallbackArr = ZAIRIdSel(friendMgr, "copySortedFriendsArray");
            }
            if ([fallbackArr isKindOfClass:[NSArray class]] && ((NSArray *)fallbackArr).count > 0) {
                [buddies addObjectsFromArray:(NSArray *)fallbackArr];
            }
        }
        if (buddies.count == 0) {
            id allDict = ZAIRIdSel(friendMgr, "copyZaloContactDictionary");
            if ([allDict isKindOfClass:[NSDictionary class]] && ((NSDictionary *)allDict).count > 0) {
                [buddies addObjectsFromArray:[(NSDictionary *)allDict allValues]];
            }
        }
    }

    for (id buddy in buddies) {
        // In Zalo BuddyEntity: `userid` is the logged-in owner's UID, while `zaloid` is the friend's UID!
        NSString *ownerUid = ZAIRStringVal(ZAIRIdSel(buddy, "userid"));
        if (!myUid.length && ownerUid.length && ![ownerUid isEqualToString:@"0"]) {
            myUid = ownerUid;
        }
        if (ZAIRBoolSel(buddy, "isDeactivated")) continue;

        NSString *uid = ZAIRStringVal(ZAIRIdSel(buddy, "zaloid"));
        if (!uid.length) {
            uid = ZAIRStringVal(ZAIRIdSel(buddy, "getContactID"));
        }
        if (!uid.length || [uid isEqualToString:@"0"] || byUid[uid]) continue;
        if (ownerUid.length && [uid isEqualToString:ownerUid]) continue;

        NSString *contactName = ZAIRStringVal(ZAIRIdSel(buddy, "contactname"));
        NSString *contactTitle = ZAIRStringVal(ZAIRIdSel(buddy, "getContactTitle"));
        NSString *displayName = ZAIRStringVal(ZAIRIdSel(buddy, "displayname"));
        NSString *title = contactName.length ? contactName : (contactTitle.length ? contactTitle : (displayName.length ? displayName : uid));

        ZAIRContactEntry *entry = [ZAIRContactEntry new];
        entry.uid = uid;
        entry.name = title;
        if (displayName.length && ![title isEqualToString:displayName]) {
            entry.subtitle = [NSString stringWithFormat:@"%@ · %@", displayName, uid];
        } else {
            entry.subtitle = uid;
        }
        byUid[uid] = entry;
    }

    // 2. Supplement: InboxDataManager recent 1-on-1 conversations (inboxList is InboxEntityList, not NSArray)
    Class inboxMgrCls = NSClassFromString(@"InboxDataManager");
    id inboxMgr = ZAIRIdSel(inboxMgrCls, "sharedInboxDataManager");
    id inboxList = inboxMgr ? ZAIRIdSel(inboxMgr, "inboxList") : nil;
    NSArray *inboxItems = nil;
    if ([inboxList isKindOfClass:[NSArray class]]) {
        inboxItems = (NSArray *)inboxList;
    } else if (inboxList) {
        id singleDict = ZAIRIdSel(inboxList, "shallowCloneSingleDict");
        if ([singleDict isKindOfClass:[NSDictionary class]] && ((NSDictionary *)singleDict).count > 0) {
            inboxItems = [(NSDictionary *)singleDict allValues];
        } else {
            id cloned = ZAIRIdSel(inboxList, "shallowClone");
            if ([cloned isKindOfClass:[NSArray class]]) {
                inboxItems = (NSArray *)cloned;
            }
        }
    }

    if ([inboxItems isKindOfClass:[NSArray class]]) {
        for (id inbox in inboxItems) {
            if (ZAIRBoolSel(inbox, "isGroupMessage") ||
                ZAIRBoolSel(inbox, "isRoomMessage") ||
                ZAIRBoolSel(inbox, "isInvitationBox") ||
                ZAIRBoolSel(inbox, "isDefaultMessage")) {
                continue;
            }
            NSString *ownerUid = ZAIRStringVal(ZAIRIdSel(inbox, "userid"));
            if (!myUid.length && ownerUid.length && ![ownerUid isEqualToString:@"0"]) {
                myUid = ownerUid;
            }
            NSString *uid = ZAIRStringVal(ZAIRIdSel(inbox, "threadid"));
            if (!uid.length || [uid isEqualToString:@"0"] || byUid[uid]) continue;
            if ((myUid.length && [uid isEqualToString:myUid]) ||
                (ownerUid.length && [uid isEqualToString:ownerUid])) {
                continue;
            }

            NSString *dn = ZAIRStringVal(ZAIRIdSel(inbox, "_displayname")) ?: ZAIRStringVal(ZAIRSafeKVC(inbox, @"_displayname"));
            if (!dn.length && friendMgr) {
                SEL dnSel = sel_registerName("displayNameForUserID:");
                if ([friendMgr respondsToSelector:dnSel]) {
                    dn = ZAIRStringVal(((id (*)(id, SEL, id))objc_msgSend)(friendMgr, dnSel, uid));
                }
            }
            ZAIRContactEntry *entry = [ZAIRContactEntry new];
            entry.uid = uid;
            entry.name = dn.length ? dn : uid;
            entry.subtitle = [NSString stringWithFormat:@"%@ · %@", ZAIRText(@"最近会话", @"Gần đây", @"Recent"), uid];
            byUid[uid] = entry;
        }
    }

    NSArray<NSString *> *wl = ZAIRGetConfigValue(@"whitelistFriends");
    NSSet<NSString *> *wlSet = [NSSet setWithArray:([wl isKindOfClass:[NSArray class]] ? wl : @[])];
    // Include any manually saved UID even if not in current list
    for (NSString *uid in wlSet) {
        if (uid.length && !byUid[uid]) {
            ZAIRContactEntry *entry = [ZAIRContactEntry new];
            entry.uid = uid;
            entry.name = uid;
            entry.subtitle = ZAIRText(@"已选白名单", @"Trong danh sách trắng", @"Whitelisted");
            byUid[uid] = entry;
        }
    }

    return [byUid.allValues sortedArrayUsingComparator:^NSComparisonResult(ZAIRContactEntry *a, ZAIRContactEntry *b) {
        BOOL aSel = [wlSet containsObject:a.uid];
        BOOL bSel = [wlSet containsObject:b.uid];
        if (aSel != bSel) return aSel ? NSOrderedAscending : NSOrderedDescending;
        return [a.name localizedCaseInsensitiveCompare:b.name];
    }];
}

#pragma mark - UI: Provider Editor (API Key Never Prefilled)

@interface ZAIRProviderEditVC : UITableViewController
@property (nonatomic, copy, nullable) NSDictionary *editingProvider;
@property (nonatomic, copy) void (^onSaved)(void);
@end

@implementation ZAIRProviderEditVC {
    UITextField *_nameField;
    UITextField *_urlField;
    UITextField *_keyField;
    UITextField *_modelField;
    UISwitch *_enabledSwitch;
    BOOL _hasExistingKey;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.editingProvider
        ? ZAIRText(@"编辑模型厂商", @"Sửa nhà cung cấp", @"Edit Provider")
        : ZAIRText(@"添加模型厂商", @"Thêm nhà cung cấp", @"Add Provider");

    NSString *pid = ZAIRStringVal(self.editingProvider[@"id"]);
    _hasExistingKey = pid.length ? ZAIRKeychainHasKey(pid) : NO;

    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:ZAIRText(@"取消", @"Hủy", @"Cancel")
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(didCancel)];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:ZAIRText(@"保存", @"Lưu", @"Save")
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(didSave)];

    _nameField = [self makeField:ZAIRText(@"例如：OpenAI / DeepSeek", @"VD: OpenAI / DeepSeek", @"e.g. OpenAI / DeepSeek")
                            text:ZAIRStringVal(self.editingProvider[@"name"])
                          secure:NO];
    _urlField = [self makeField:@"https://api.openai.com/v1"
                           text:ZAIRStringVal(self.editingProvider[@"baseURL"])
                         secure:NO];
    _urlField.keyboardType = UIKeyboardTypeURL;

    // Security rule: NEVER prefill stored API key into text field!
    NSString *keyPlaceholder = _hasExistingKey
        ? ZAIRText(@"已保存密钥（留空则保持不变）", @"Đã lưu khóa (để trống để giữ nguyên)", @"Key saved (leave blank to keep)")
        : ZAIRText(@"请输入 API Key (sk-...)", @"Nhập API Key (sk-...)", @"Enter API Key (sk-...)");
    _keyField = [self makeField:keyPlaceholder text:@"" secure:YES];

    _modelField = [self makeField:ZAIRText(@"例如：gpt-4o-mini / deepseek-chat", @"VD: gpt-4o-mini", @"e.g. gpt-4o-mini")
                             text:ZAIRStringVal(self.editingProvider[@"model"])
                           secure:NO];

    _enabledSwitch = [UISwitch new];
    _enabledSwitch.on = self.editingProvider ? [self.editingProvider[@"enabled"] boolValue] : YES;
}

- (UITextField *)makeField:(NSString *)placeholder text:(NSString *)text secure:(BOOL)secure {
    UITextField *tf = [UITextField new];
    tf.placeholder = placeholder;
    tf.text = text ?: @"";
    tf.secureTextEntry = secure;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    tf.font = [UIFont systemFontOfSize:15.0];
    tf.translatesAutoresizingMaskIntoConstraints = NO;
    return tf;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.editingProvider ? 2 : 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (section == 0) ? 5 : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return ZAIRText(
            @"API 接口自动兼容带或不带 /v1/chat/completions 后缀；密钥加密存于系统 Keychain，编辑页绝不回填明文。更新密钥后会自动解除鉴权暂停状态。",
            @"URL tự động hỗ trợ có hoặc không có /v1/chat/completions; API Key lưu an toàn trong Keychain và không bao giờ hiển thị lại.",
            @"API URL auto-handles /v1/chat/completions suffix. Keys are stored in Keychain and never prefilled."
        );
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    if (indexPath.section == 1) {
        cell.textLabel.text = ZAIRText(@"删除此厂商", @"Xóa nhà cung cấp này", @"Delete Provider");
        cell.textLabel.textColor = [UIColor systemRedColor];
        cell.textLabel.textAlignment = NSTextAlignmentCenter;
        return cell;
    }

    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (indexPath.row == 4) {
        cell.textLabel.text = ZAIRText(@"启用该厂商（参与失败切换）", @"Bật nhà cung cấp (dùng khi chuyển dự phòng)", @"Enable Provider (Failover)");
        cell.accessoryView = _enabledSwitch;
        return cell;
    }

    NSArray<NSString *> *labels = @[
        ZAIRText(@"名称", @"Tên", @"Name"),
        ZAIRText(@"API 接口", @"URL API", @"API URL"),
        ZAIRText(@"密钥", @"API Key", @"API Key"),
        ZAIRText(@"模型名", @"Mô hình", @"Model"),
    ];
    NSArray<UITextField *> *fields = @[ _nameField, _urlField, _keyField, _modelField ];

    UILabel *lbl = [UILabel new];
    lbl.text = labels[indexPath.row];
    lbl.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
    lbl.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:lbl];

    UITextField *tf = fields[indexPath.row];
    [cell.contentView addSubview:tf];

    [NSLayoutConstraint activateConstraints:@[
        [lbl.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16.0],
        [lbl.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
        [lbl.widthAnchor constraintEqualToConstant:76.0],
        [tf.leadingAnchor constraintEqualToAnchor:lbl.trailingAnchor constant:8.0],
        [tf.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16.0],
        [tf.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:10.0],
        [tf.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-10.0],
    ]];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1 && self.editingProvider) {
        NSString *pid = ZAIRStringVal(self.editingProvider[@"id"]);
        ZAIRDeleteProvider(pid);
        if (self.onSaved) self.onSaved();
        [self dismissViewControllerAnimated:YES completion:nil];
    }
}

- (void)didCancel {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)didSave {
    NSString *name = [_nameField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *url = [_urlField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *key = [_keyField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *model = [_modelField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    if (!name.length || !url.length || !model.length || (!_hasExistingKey && !key.length)) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:ZAIRText(@"信息不完整", @"Thiếu thông tin", @"Incomplete")
                                                                       message:ZAIRText(@"请填写名称、API 接口、密钥和模型名。", @"Vui lòng điền tên, URL, API Key và mô hình.", @"Please fill in name, API URL, API key, and model.")
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    NSString *pid = ZAIRStringVal(self.editingProvider[@"id"]);
    if (!pid.length) pid = [NSUUID UUID].UUIDString;

    NSDictionary *dict = @{
        @"id": pid,
        @"name": name,
        @"baseURL": url,
        @"model": model,
        @"enabled": @(_enabledSwitch.isOn),
        @"authPaused": self.editingProvider ? (self.editingProvider[@"authPaused"] ?: @NO) : @NO,
        @"lastError": self.editingProvider ? (self.editingProvider[@"lastError"] ?: @"") : @"",
    };

    ZAIRUpsertProvider(dict, key.length ? key : nil);
    if (self.onSaved) self.onSaved();
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

#pragma mark - UI: Searchable Friend Whitelist Picker

@interface ZAIRFriendWhitelistVC : UITableViewController <UISearchResultsUpdating>
@property (nonatomic, copy) void (^onChanged)(void);
@end

@implementation ZAIRFriendWhitelistVC {
    NSArray<ZAIRContactEntry *> *_allEntries;
    NSArray<ZAIRContactEntry *> *_filtered;
    NSMutableSet<NSString *> *_selectedUids;
    UISearchController *_searchController;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    NSArray *saved = ZAIRGetConfigValue(@"whitelistFriends");
    _selectedUids = [NSMutableSet setWithArray:([saved isKindOfClass:[NSArray class]] ? saved : @[])];
    _allEntries = ZAIRLoadAllFriendsAndRecentUsers();
    _filtered = _allEntries;

    [self updateTitle];

    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:ZAIRText(@"清空", @"Xóa hết", @"Clear")
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(didTapClear)];

    _searchController = [[UISearchController alloc] initWithSearchResultsController:nil];
    _searchController.searchResultsUpdater = self;
    _searchController.obscuresBackgroundDuringPresentation = NO;
    _searchController.searchBar.placeholder = ZAIRText(@"搜索备注、昵称或 UID", @"Tìm tên hoặc UID", @"Search name or UID");
    self.navigationItem.searchController = _searchController;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;
}

- (void)updateTitle {
    self.title = [NSString stringWithFormat:@"%@ (%lu)",
                  ZAIRText(@"白名单好友", @"Danh sách trắng", @"Friend Whitelist"),
                  (unsigned long)_selectedUids.count];
}

- (void)saveSelection {
    ZAIRSetConfigValue(@"whitelistFriends", _selectedUids.allObjects);
    [self updateTitle];
    if (self.onChanged) self.onChanged();
}

- (void)didTapClear {
    [_selectedUids removeAllObjects];
    [self saveSelection];
    [self.tableView reloadData];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    NSString *kw = [searchController.searchBar.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!kw.length) {
        _filtered = _allEntries;
    } else {
        NSMutableArray<ZAIRContactEntry *> *hits = [NSMutableArray array];
        for (ZAIRContactEntry *e in _allEntries) {
            if ([e.name rangeOfString:kw options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [e.uid rangeOfString:kw options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [e.subtitle rangeOfString:kw options:NSCaseInsensitiveSearch].location != NSNotFound) {
                [hits addObject:e];
            }
        }
        _filtered = hits;
    }
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return _filtered.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return ZAIRText(
        @"白名单为空时不会自动回复任何好友；勾选后仅对已选好友开启单聊 AI 自动回复。",
        @"Nếu danh sách trắng trống, AI sẽ không tự trả lời bất kỳ bạn bè nào.",
        @"When whitelist is empty, no friends receive auto-replies."
    );
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *rid = @"ZAIRFriendCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:rid];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:rid];
    }
    ZAIRContactEntry *e = _filtered[indexPath.row];
    cell.textLabel.text = e.name;
    cell.detailTextLabel.text = e.subtitle;
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.accessoryType = [_selectedUids containsObject:e.uid] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    ZAIRContactEntry *e = _filtered[indexPath.row];
    if ([_selectedUids containsObject:e.uid]) {
        [_selectedUids removeObject:e.uid];
    } else {
        [_selectedUids addObject:e.uid];
    }
    [self saveSelection];
    [tableView reloadRowsAtIndexPaths:@[ indexPath ] withRowAnimation:UITableViewRowAnimationNone];
}

@end

#pragma mark - UI: System Prompt / Persona Editor

@interface ZAIRSystemPromptVC : UIViewController
@property (nonatomic, copy) void (^onSaved)(void);
@end

@implementation ZAIRSystemPromptVC {
    UITextView *_textView;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = ZAIRText(@"人设与回复限制", @"Tính cách & Giới hạn", @"Persona & Rules");
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];

    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:ZAIRText(@"保存", @"Lưu", @"Save")
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(didSave)];

    UILabel *hint = [UILabel new];
    hint.numberOfLines = 0;
    hint.font = [UIFont systemFontOfSize:13.0];
    hint.textColor = [UIColor secondaryLabelColor];
    hint.text = ZAIRText(
        @"此提示词仅用于自动回复（问答测试不注入）。代码层已强制单会话隔离，AI 绝不会读取其他好友或群聊的对话内容。",
        @"Prompt này chỉ áp dụng cho tự động trả lời. Mã nguồn đã cách ly nghiêm ngặt từng hội thoại, AI không thể đọc nội dung cuộc trò chuyện khác.",
        @"Applied to auto-replies only. Conversations are strictly isolated in code so AI never accesses other chats."
    );
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:hint];

    _textView = [UITextView new];
    _textView.font = [UIFont systemFontOfSize:15.0];
    _textView.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    _textView.textColor = [UIColor labelColor];
    _textView.layer.cornerRadius = 12.0;
    _textView.textContainerInset = UIEdgeInsetsMake(12.0, 10.0, 12.0, 10.0);
    NSString *cur = ZAIRStringVal(ZAIRGetConfigValue(@"systemPrompt"));
    _textView.text = cur.length ? cur : ZAIRDefaultSystemPrompt();
    _textView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_textView];

    UIButton *resetBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [resetBtn setTitle:ZAIRText(@"恢复默认（A Hai(阿海) · 温柔简短）", @"Khôi phục mặc định (A Hai)", @"Reset to Default (A Hai)")
              forState:UIControlStateNormal];
    resetBtn.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
    [resetBtn addTarget:self action:@selector(didReset) forControlEvents:UIControlEventTouchUpInside];
    resetBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:resetBtn];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [hint.topAnchor constraintEqualToAnchor:safe.topAnchor constant:14.0],
        [hint.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16.0],
        [hint.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16.0],

        [_textView.topAnchor constraintEqualToAnchor:hint.bottomAnchor constant:12.0],
        [_textView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16.0],
        [_textView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16.0],
        [_textView.heightAnchor constraintEqualToConstant:200.0],

        [resetBtn.topAnchor constraintEqualToAnchor:_textView.bottomAnchor constant:14.0],
        [resetBtn.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
    ]];
}

- (void)didReset {
    _textView.text = ZAIRDefaultSystemPrompt();
}

- (void)didSave {
    NSString *trimmed = [_textView.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    ZAIRSetConfigValue(@"systemPrompt", trimmed.length ? trimmed : ZAIRDefaultSystemPrompt());
    if (self.onSaved) self.onSaved();
    [self.navigationController popViewControllerAnimated:YES];
}

@end

#pragma mark - UI: Main AI Reply Settings View Controller

@interface ZAIRSettingsViewController : UITableViewController
@end

@implementation ZAIRSettingsViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = ZAIRText(@"AI 自动回复", @"Trả lời tự động AI", @"AI Auto-Reply");
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    if (self.navigationController.viewControllers.firstObject == self) {
        self.navigationItem.leftBarButtonItem =
            [[UIBarButtonItem alloc] initWithTitle:ZAIRText(@"关闭", @"Đóng", @"Close")
                                             style:UIBarButtonItemStylePlain
                                            target:self
                                            action:@selector(didClose)];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}

- (void)didClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 4;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1; // Master switch
    if (section == 1) return ZAIRProvidersSnapshot().count + 2; // Providers + Add + Q&A Test
    if (section == 2) return 4; // Single chat switch, Whitelist picker, Group switch, Group @me switch
    return 3; // System prompt / Persona, Context enabled, Context count
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return ZAIRText(@"总控", @"Điều khiển", @"General");
    if (section == 1) return ZAIRText(@"模型厂商（点击切换当前 / 信息按钮编辑）", @"Nhà cung cấp AI", @"AI Providers");
    if (section == 2) return ZAIRText(@"回复范围（安全白名单）", @"Phạm vi trả lời", @"Reply Scope");
    return ZAIRText(@"人设与上下文", @"Tính cách & Ngữ cảnh", @"Persona & Context");
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        NSString *st = ZAIRGetLastStatus();
        if (st.length) {
            return [NSString stringWithFormat:@"%@ %@",
                    ZAIRText(@"最近状态：", @"Trạng thái gần đây:", @"Last status:"), st];
        }
        return nil;
    }
    if (section == 1) {
        return ZAIRText(
            @"自动回复按列表顺序失败切换；若遇到 401/403 鉴权失败将自动暂停该厂商，更新密钥或问答测试通过后恢复。",
            @"Tự động chuyển sang nhà cung cấp tiếp theo khi lỗi; lỗi 401/403 sẽ tạm dừng cho đến khi cập nhật khóa hoặc kiểm tra thành công.",
            @"Failover follows list order. HTTP 401/403 pauses a provider until its key is updated or Q&A test succeeds."
        );
    }
    if (section == 2) {
        return ZAIRText(
            @"好友默认白名单模式：白名单为空时绝不回复任何好友。群聊范围独立控制。",
            @"Mặc định danh sách trắng: khi trống sẽ không trả lời bất kỳ bạn bè nào.",
            @"Default whitelist mode: empty whitelist never replies to any friend. Group scope is independent."
        );
    }
    if (section == 3) {
        return ZAIRText(
            @"严格按当前会话隔离上下文，绝不读取或混入其他好友/群聊的对话内容。",
            @"Ngữ cảnh được cách ly nghiêm ngặt theo từng cuộc trò chuyện, không bao giờ đọc nội dung hội thoại khác.",
            @"Context is strictly isolated per conversation and never accesses other chats."
        );
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 1) {
        NSArray<NSDictionary *> *providers = ZAIRProvidersSnapshot();
        if (indexPath.row < (NSInteger)providers.count) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            NSDictionary *p = providers[indexPath.row];
            NSString *pid = ZAIRStringVal(p[@"id"]);
            NSString *activeId = ZAIRStringVal(ZAIRGetConfigValue(@"activeProviderId"));
            BOOL isActive = [pid isEqualToString:activeId];
            BOOL enabled = [p[@"enabled"] boolValue];
            BOOL paused = [p[@"authPaused"] boolValue];
            NSString *lastErr = ZAIRStringVal(p[@"lastError"]);

            NSString *prefix = isActive ? @"✓ " : @"   ";
            cell.textLabel.text = [NSString stringWithFormat:@"%@%@ (%@)", prefix, ZAIRStringVal(p[@"name"]) ?: @"", ZAIRStringVal(p[@"model"]) ?: @""];
            cell.textLabel.font = isActive ? [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold] : [UIFont systemFontOfSize:15.0];

            if (paused) {
                cell.detailTextLabel.text = [NSString stringWithFormat:@"⏸ %@", lastErr.length ? lastErr : ZAIRText(@"鉴权失败已暂停", @"Tạm dừng (401/403)", @"Auth paused")];
                cell.detailTextLabel.textColor = [UIColor systemOrangeColor];
            } else if (!enabled) {
                cell.detailTextLabel.text = ZAIRText(@"已禁用", @"Đã tắt", @"Disabled");
                cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
            } else if (lastErr.length) {
                cell.detailTextLabel.text = [NSString stringWithFormat:@"⚠ %@", lastErr];
                cell.detailTextLabel.textColor = [UIColor systemRedColor];
            } else {
                cell.detailTextLabel.text = ZAIRStringVal(p[@"baseURL"]);
                cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
            }
            cell.accessoryType = UITableViewCellAccessoryDetailButton;
            return cell;
        }

        UITableViewCell *actionCell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        if (indexPath.row == (NSInteger)providers.count) {
            actionCell.textLabel.text = ZAIRText(@"＋ 添加模型厂商", @"＋ Thêm nhà cung cấp", @"＋ Add Provider");
            actionCell.textLabel.textColor = [UIColor systemBlueColor];
        } else {
            actionCell.textLabel.text = ZAIRText(@"🧪 问答测试（当前厂商）", @"🧪 Kiểm tra hỏi đáp", @"🧪 Q&A Test (Current Provider)");
            actionCell.textLabel.textColor = [UIColor systemGreenColor];
        }
        return actionCell;
    }

    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    if (indexPath.section == 0) {
        cell.textLabel.text = ZAIRText(@"启用 AI 自动回复", @"Bật tự động trả lời AI", @"Enable AI Auto-Reply");
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch *sw = [UISwitch new];
        sw.on = ZAIRIsEnabled();
        [sw addTarget:self action:@selector(toggleMaster:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    } else if (indexPath.section == 2) {
        if (indexPath.row == 0) {
            cell.textLabel.text = ZAIRText(@"开启好友单聊回复", @"Bật trả lời chat đơn", @"Reply in Direct Chats");
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            UISwitch *sw = [UISwitch new];
            sw.on = [ZAIRGetConfigValue(@"singleChatEnabled") boolValue];
            [sw addTarget:self action:@selector(toggleSingleChat:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
        } else if (indexPath.row == 1) {
            NSArray *wl = ZAIRGetConfigValue(@"whitelistFriends");
            NSUInteger count = [wl isKindOfClass:[NSArray class]] ? wl.count : 0;
            cell.textLabel.text = ZAIRText(@"白名单好友", @"Bạn bè danh sách trắng", @"Friend Whitelist");
            cell.detailTextLabel.text = count > 0
                ? [NSString stringWithFormat:ZAIRText(@"已选 %lu 人", @"Đã chọn %lu", @"%lu selected"), (unsigned long)count]
                : ZAIRText(@"未选（不回复）", @"Trống (không trả lời)", @"Empty (off)");
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 2) {
            cell.textLabel.text = ZAIRText(@"开启群聊自动回复", @"Bật trả lời nhóm", @"Reply in Group Chats");
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            UISwitch *sw = [UISwitch new];
            sw.on = [ZAIRGetConfigValue(@"groupChatEnabled") boolValue];
            [sw addTarget:self action:@selector(toggleGroupChat:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
        } else {
            cell.textLabel.text = ZAIRText(@"群聊仅被 @我 时触发", @"Chỉ trả lời nhóm khi @tôi", @"Group: Only When @Mentioned");
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            UISwitch *sw = [UISwitch new];
            sw.on = [ZAIRGetConfigValue(@"groupOnlyWhenMentioned") boolValue];
            [sw addTarget:self action:@selector(toggleGroupMention:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
        }
    } else if (indexPath.section == 3) {
        if (indexPath.row == 0) {
            NSString *curPrompt = ZAIRStringVal(ZAIRGetConfigValue(@"systemPrompt"));
            BOOL isDefault = (!curPrompt.length || [curPrompt isEqualToString:ZAIRDefaultSystemPrompt()]);
            cell.textLabel.text = ZAIRText(@"人设与回复限制", @"Tính cách & Giới hạn", @"Persona & Rules");
            cell.detailTextLabel.text = isDefault
                ? ZAIRText(@"A Hai(阿海) · 温柔简短", @"A Hai · Ngắn & dịu dàng", @"A Hai · Short & Gentle")
                : ZAIRText(@"已自定义", @"Tùy chỉnh", @"Custom");
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (indexPath.row == 1) {
            cell.textLabel.text = ZAIRText(@"启用关联上下文", @"Bật ngữ cảnh hội thoại", @"Include Recent Context");
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            UISwitch *sw = [UISwitch new];
            sw.on = [ZAIRGetConfigValue(@"contextEnabled") boolValue];
            [sw addTarget:self action:@selector(toggleContext:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
        } else {
            NSInteger cnt = [ZAIRGetConfigValue(@"contextCount") integerValue];
            cell.textLabel.text = ZAIRText(@"关联消息条数", @"Số tin nhắn ngữ cảnh", @"Context Messages");
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%ld", (long)cnt];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        }
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView accessoryButtonTappedForRowWithIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section != 1) return;
    NSArray<NSDictionary *> *providers = ZAIRProvidersSnapshot();
    if (indexPath.row >= (NSInteger)providers.count) return;
    [self openProviderEditor:providers[indexPath.row]];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == 1) {
        NSArray<NSDictionary *> *providers = ZAIRProvidersSnapshot();
        if (indexPath.row < (NSInteger)providers.count) {
            NSString *pid = ZAIRStringVal(providers[indexPath.row][@"id"]);
            if (pid.length) {
                ZAIRSetConfigValue(@"activeProviderId", pid);
                [self.tableView reloadData];
            }
        } else if (indexPath.row == (NSInteger)providers.count) {
            [self openProviderEditor:nil];
        } else {
            [self runQATest];
        }
    } else if (indexPath.section == 2 && indexPath.row == 1) {
        ZAIRFriendWhitelistVC *vc = [ZAIRFriendWhitelistVC new];
        __weak typeof(self) weakSelf = self;
        vc.onChanged = ^{
            [weakSelf.tableView reloadData];
        };
        [self.navigationController pushViewController:vc animated:YES];
    } else if (indexPath.section == 3 && indexPath.row == 0) {
        ZAIRSystemPromptVC *vc = [ZAIRSystemPromptVC new];
        __weak typeof(self) weakSelf = self;
        vc.onSaved = ^{
            [weakSelf.tableView reloadData];
        };
        [self.navigationController pushViewController:vc animated:YES];
    } else if (indexPath.section == 3 && indexPath.row == 2) {
        [self chooseContextCount];
    }
}

- (void)openProviderEditor:(NSDictionary * _Nullable)provider {
    ZAIRProviderEditVC *editVC = [ZAIRProviderEditVC new];
    editVC.editingProvider = provider;
    __weak typeof(self) weakSelf = self;
    editVC.onSaved = ^{
        [weakSelf.tableView reloadData];
    };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:editVC];
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)runQATest {
    NSArray<NSDictionary *> *providers = ZAIRProvidersSnapshot();
    NSString *activeId = ZAIRStringVal(ZAIRGetConfigValue(@"activeProviderId"));
    NSDictionary *current = nil;
    for (NSDictionary *p in providers) {
        if ([ZAIRStringVal(p[@"id"]) isEqualToString:activeId]) {
            current = p;
            break;
        }
    }
    if (!current && providers.count > 0) current = providers[0];

    if (!current) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:ZAIRText(@"未配置厂商", @"Chưa có nhà cung cấp", @"No Provider")
                                                                   message:ZAIRText(@"请先添加一个模型厂商。", @"Vui lòng thêm nhà cung cấp trước.", @"Please add a provider first.")
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }

    UIAlertController *loading = [UIAlertController alertControllerWithTitle:ZAIRText(@"正在测试...", @"Đang kiểm tra...", @"Testing...")
                                                                     message:[NSString stringWithFormat:@"%@ (%@)", current[@"name"], current[@"model"]]
                                                              preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:loading animated:YES completion:nil];

    NSString *pid = ZAIRStringVal(current[@"id"]);
    // Q&A Test: current provider ONLY, fixed sentence, NO system prompt
    NSArray *testMessages = @[ @{ @"role": @"user", @"content": ZAIRTestPromptText } ];
    ZAIRRequestSingleProvider(current, testMessages, ^(NSString *replyText, NSInteger httpStatus, NSString *errorMsg, NSTimeInterval elapsedSec) {
        if (replyText.length) {
            ZAIRUpdateProviderStatus(pid, @NO, @"");
        } else if (httpStatus == 401 || httpStatus == 403) {
            ZAIRUpdateProviderStatus(pid, @YES, errorMsg ?: @"401/403");
        } else {
            ZAIRUpdateProviderStatus(pid, nil, errorMsg ?: @"Error");
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            [loading dismissViewControllerAnimated:YES completion:^{
                [self.tableView reloadData];
                NSString *title = replyText.length
                    ? [NSString stringWithFormat:@"%@ (%.2fs)", ZAIRText(@"测试成功", @"Thành công", @"Success"), elapsedSec]
                    : [NSString stringWithFormat:@"%@ (%.2fs)", ZAIRText(@"测试失败", @"Thất bại", @"Failed"), elapsedSec];
                NSString *body = replyText.length ? replyText : (errorMsg ?: @"Unknown error");
                UIAlertController *resAlert = [UIAlertController alertControllerWithTitle:title
                                                                                  message:body
                                                                           preferredStyle:UIAlertControllerStyleAlert];
                [resAlert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:resAlert animated:YES completion:nil];
            }];
        });
    });
}

- (void)chooseContextCount {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:ZAIRText(@"关联上下文条数", @"Số tin nhắn ngữ cảnh", @"Context Message Count")
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSNumber *num in @[ @4, @8, @12, @20 ]) {
        [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"%ld %@", (long)num.integerValue, ZAIRText(@"条", @"tin", @"msgs")]
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *action) {
            ZAIRSetConfigValue(@"contextCount", num);
            [self.tableView reloadData];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:ZAIRText(@"取消", @"Hủy", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)toggleMaster:(UISwitch *)sw { ZAIRSetConfigValue(@"enabled", @(sw.isOn)); }
- (void)toggleSingleChat:(UISwitch *)sw { ZAIRSetConfigValue(@"singleChatEnabled", @(sw.isOn)); }
- (void)toggleGroupChat:(UISwitch *)sw { ZAIRSetConfigValue(@"groupChatEnabled", @(sw.isOn)); }
- (void)toggleGroupMention:(UISwitch *)sw { ZAIRSetConfigValue(@"groupOnlyWhenMentioned", @(sw.isOn)); }
- (void)toggleContext:(UISwitch *)sw { ZAIRSetConfigValue(@"contextEnabled", @(sw.isOn)); }

@end

void ZAIROpenSettings(UIViewController *presentingViewController) {
    if (!presentingViewController) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        ZAIRSettingsViewController *vc = [ZAIRSettingsViewController new];
        if (presentingViewController.navigationController) {
            [presentingViewController.navigationController pushViewController:vc animated:YES];
        } else {
            UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
            UINavigationBarAppearance *appearance = [UINavigationBarAppearance new];
            [appearance configureWithDefaultBackground];
            nav.navigationBar.standardAppearance = appearance;
            nav.navigationBar.scrollEdgeAppearance = appearance;
            nav.navigationBar.barStyle = UIBarStyleDefault;
            nav.navigationBar.tintColor = [UIColor systemBlueColor];
            [presentingViewController presentViewController:nav animated:YES completion:nil];
        }
    });
}

#pragma mark - Module Install

void ZAIRInstall(void) {
    if (ZAIRInstalled) return;
    ZAIRBootTimestamp = CACurrentMediaTime();

    Class convCls = NSClassFromString(@"ConversationModel");
    if (!convCls) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            ZAIRInstall();
        });
        return;
    }

    os_unfair_lock_lock(&ZAIRStateLock);
    ZAIREnsureConfigLoadedLocked();
    os_unfair_lock_unlock(&ZAIRStateLock);

    SEL sel = sel_registerName("insertIncomingMsg:completion:");
    Method m = class_getInstanceMethod(convCls, sel);
    if (m) {
        IMP orig = method_getImplementation(m);
        if (orig != (IMP)ZAIRHookInsertIncomingMsg) {
            ZAIROrigInsertIncomingMsg = (void (*)(id, SEL, id, id))orig;
            method_setImplementation(m, (IMP)ZAIRHookInsertIncomingMsg);
        }
    }

    // Also hook ChatDataFlow incoming entrypoints so messages received while chat VC is closed are never missed
    Class flowCls = NSClassFromString(@"ChatDataFlow");
    if (flowCls) {
        SEL addChatSel = sel_registerName("addChat:byUserId:willAlert:fromSrc:insertDBsuccess:insertDBFailure:");
        Method mAdd = class_getInstanceMethod(flowCls, addChatSel);
        if (mAdd) {
            IMP orig = method_getImplementation(mAdd);
            if (orig != (IMP)ZAIRHookAddChat) {
                ZAIROrigAddChat = (void (*)(id, SEL, id, id, BOOL, NSInteger, id, id))orig;
                method_setImplementation(mAdd, (IMP)ZAIRHookAddChat);
            }
        }
        SEL addChatsSel = sel_registerName("addChats:byUserId:willAlert:fromSrc:insertDBsuccess:insertDBFailure:");
        Method mAdds = class_getInstanceMethod(flowCls, addChatsSel);
        if (mAdds) {
            IMP orig = method_getImplementation(mAdds);
            if (orig != (IMP)ZAIRHookAddChats) {
                ZAIROrigAddChats = (void (*)(id, SEL, id, id, BOOL, NSInteger, id, id))orig;
                method_setImplementation(mAdds, (IMP)ZAIRHookAddChats);
            }
        }
    }

    ZAIRInstalled = YES;
    NSLog(@"[ZolaRK][AIReply] Stage 1 installed (enabled=%d, providers=%lu)",
          ZAIRIsEnabled(),
          (unsigned long)ZAIRProvidersSnapshot().count);
}
