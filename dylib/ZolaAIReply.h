#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

FOUNDATION_EXPORT void ZAIRInstall(void);
FOUNDATION_EXPORT BOOL ZAIRIsEnabled(void);
FOUNDATION_EXPORT void ZAIROpenSettings(UIViewController *presentingViewController);

#ifdef __cplusplus
}
#endif
