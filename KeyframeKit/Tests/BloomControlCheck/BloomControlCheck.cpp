#include "BloomControlCheck.h"
#include "bloom/Kernel.h"

// Place the host readback exactly between the first two render callbacks.
// A wall-clock timer test would only occasionally hit this window.
KFBloomControlCheck KFCheckBloomControls(void) {
    bloom::Kernel kernel;
    kernel.prepare(48000);
    auto finish = [&] {
        kernel.process(nullptr, nullptr, 512);
        kernel.end();
        return kernel.status();
    };
    KFBloomControlCheck result{};
    kernel.postParam(bloom::kEnable, 1);
    result.pendingBeforeRender = !kernel.status().caughtUp;
    kernel.begin({}, false);
    auto status = kernel.status();
    result.pendingDuringRender = !status.caughtUp;
    // Match the host's decision about clearing its Enable control.
    if (status.caughtUp && !status.armed && kernel.latestParam(bloom::kEnable) >= 0.5f)
        kernel.postParam(bloom::kEnable, 0);
    finish();
    kernel.begin({}, false);
    status = finish();
    result.armedAfterRender = status.caughtUp && status.armed;

    kernel.begin({}, false);
    kernel.postReset();
    result.resetStillPending = !finish().caughtUp;
    kernel.begin({}, false);
    status = finish();
    result.resetDisarmed = status.caughtUp && !status.armed;

    kernel.postParam(bloom::kEnable, 0);
    kernel.postParam(bloom::kEnable, 1);
    kernel.postParam(bloom::kPanic, 1);
    kernel.begin({}, false);
    status = finish();
    result.panicWon = status.caughtUp && !status.armed;
    kernel.begin({}, false);
    result.stayedOff = !finish().armed;
    return result;
}
