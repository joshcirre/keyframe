#pragma once
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    bool pendingBeforeRender;
    bool pendingDuringRender;
    bool armedAfterRender;
    bool resetStillPending;
    bool resetDisarmed;
    bool panicWon;
    bool stayedOff;
} KFBloomControlCheck;

KFBloomControlCheck KFCheckBloomControls(void);

#ifdef __cplusplus
}
#endif
