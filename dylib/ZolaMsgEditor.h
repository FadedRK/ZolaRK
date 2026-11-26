#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

FOUNDATION_EXPORT void ZMEInstall(void);
FOUNDATION_EXPORT BOOL ZMEIsEnabled(void);
FOUNDATION_EXPORT void ZMESetEnabled(BOOL enabled);
FOUNDATION_EXPORT NSUInteger ZMEEditedMessageCount(void);
FOUNDATION_EXPORT NSUInteger ZMEClearAllEdits(void);

#ifdef __cplusplus
}
#endif
