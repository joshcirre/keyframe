#import "StudioBloom.h"
#import <AudioToolbox/AudioToolbox.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <memory>
#include <vector>

namespace {
constexpr unsigned rate = 44100;
constexpr unsigned ramp = 256;

struct Track {
    const int16_t *data;
    float left, right, gain, step = 0, destination;
    unsigned remaining = 0;
    std::atomic<float> requested;
};

struct Scene {
    // Immutable buffers and pointers are retained and destroyed on the control thread.
    __strong NSArray<NSData *> *audio;
    std::vector<Track> tracks;
    uint64_t epoch = 0;
    unsigned frames = 0, head = 0, fade = 0;
    bool align = false;
    Scene *next = nullptr;

    explicit Scene(NSArray<NSData *> *layers) : audio([layers copy]), tracks(layers.count) {}

    void prepare() {
        for (auto &track : tracks) {
            float gain = track.requested.load(std::memory_order_relaxed);
            if (gain != track.destination) {
                track.destination = gain;
                track.step = (gain - track.gain) / ramp;
                track.remaining = ramp;
            }
        }
    }

    void tick(float &l, float &r, float level) {
        for (auto &track : tracks) {
            if (track.remaining) {
                track.gain += track.step;
                if (!--track.remaining) track.gain = track.destination;
            }
            float scale = track.gain * level / 32768.f;
            l += track.data[2 * head] * track.left * scale;
            r += track.data[2 * head + 1] * track.right * scale;
        }
        if (++head == frames) head = 0;
    }
};

struct Deck {
    // The audio thread only moves pointers between queues. Neither a fader
    // move nor a cue switch needs a lock, allocation or ARC call in render().
    std::atomic<Scene *> pending{nullptr}, retired{nullptr};
    std::atomic<uint64_t> epoch{1};
    std::atomic<unsigned> position{0};
    Scene *current = nullptr, *tail = nullptr;
    unsigned elapsed = 0;

    void retire(Scene *scene) {
        if (!scene) return;
        Scene *head = retired.load();
        do { scene->next = head; } while (!retired.compare_exchange_weak(head, scene));
    }

    void reclaim() {
        auto *p = retired.exchange(nullptr);
        while (p) { auto *next = p->next; delete p; p = next; }
    }

    ~Deck() {
        delete pending.load();
        delete current;
        delete tail;
        reclaim();
    }

    void render(float *left, float *right, unsigned count) {
        Scene *incoming = pending.exchange(nullptr);
        const uint64_t run = epoch.load();
        if (current && current->epoch != run) {
            retire(current); retire(tail);
            current = tail = nullptr;
        }
        if (incoming) {
            if (incoming->epoch != run) { retire(incoming); }
            else {
                retire(tail);
                tail = current;
                current = incoming;
                elapsed = 0;
                if (tail && current->align && tail->frames == current->frames) current->head = tail->head;
            }
        }
        if (current) current->prepare();
        if (tail) tail->prepare();
        for (unsigned i = 0; i < count; ++i) {
            float l = 0, r = 0;
            if (current) {
                float gain = elapsed < current->fade ? float(++elapsed) / current->fade : 1.f;
                current->tick(l, r, gain);
                if (tail) {
                    tail->tick(l, r, 1.f - gain);
                    if (elapsed >= current->fade) { retire(tail); tail = nullptr; }
                }
            }
            left[i] = std::clamp(l, -1.f, 1.f);
            right[i] = std::clamp(r, -1.f, 1.f);
        }
        position.store(current ? current->head : 0, std::memory_order_relaxed);
    }
};

// An AudioQueue can bind to a specific output before it opens any hardware.
// AVAudioEngine opens the default route when creating outputNode, which can
// block even if the player intends to use a completely different device.
struct Monitor {
    static constexpr unsigned frames = 512;
    static constexpr unsigned bytes = frames * 2 * sizeof(float);
    AudioQueueRef queue = nullptr;
    Deck *deck = nullptr;
    std::atomic<bool> active{false};

    static void supply(void *raw, AudioQueueRef queue, AudioQueueBufferRef buffer) {
        auto &self = *static_cast<Monitor *>(raw);
        if (!self.active.load()) return;
        float left[frames], right[frames];
        self.deck->render(left, right, frames);
        auto *out = static_cast<float *>(buffer->mAudioData);
        for (unsigned i = 0; i < frames; ++i) {
            out[2 * i] = left[i];
            out[2 * i + 1] = right[i];
        }
        buffer->mAudioDataByteSize = bytes;
        if (self.active.load() && AudioQueueEnqueueBuffer(queue, buffer, 0, nullptr) != noErr)
            self.active.store(false);
    }

    static void deviceChanged(void *raw, AudioQueueRef, AudioQueuePropertyID) {
        static_cast<Monitor *>(raw)->active.store(false);
    }

    bool open(Deck *source, CFStringRef device) {
        deck = source;
        const AudioStreamBasicDescription format{rate, kAudioFormatLinearPCM,
            kAudioFormatFlagsNativeFloatPacked, 8, 1, 8, 2, 32, 0};
        if (AudioQueueNewOutput(&format, supply, this, nullptr, nullptr, 0, &queue) != noErr ||
            AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &device, sizeof(device)) != noErr)
            return false;
        for (int i = 0; i < 3; ++i) {
            AudioQueueBufferRef buffer = nullptr;
            if (AudioQueueAllocateBuffer(queue, bytes, &buffer) != noErr) return false;
            std::memset(buffer->mAudioData, 0, bytes);
            buffer->mAudioDataByteSize = bytes;
            if (AudioQueueEnqueueBuffer(queue, buffer, 0, nullptr) != noErr) return false;
        }
        active.store(true);
        return AudioQueueStart(queue, nullptr) == noErr &&
            AudioQueueAddPropertyListener(queue, kAudioQueueProperty_CurrentDevice, deviceChanged, this) == noErr;
    }

    bool running() const {
        UInt32 value = 0, size = sizeof(value);
        return active.load() && AudioQueueGetProperty(queue, kAudioQueueProperty_IsRunning, &value, &size) == noErr && value;
    }

    ~Monitor() {
        active.store(false);
        if (queue) {
            AudioQueueRemovePropertyListener(queue, kAudioQueueProperty_CurrentDevice, deviceChanged, this);
            AudioQueueDispose(queue, true);
        }
    }
};
}

@implementation KFStageDeck {
    std::shared_ptr<Deck> _deck;
    std::unique_ptr<Monitor> _monitor;
    Scene *_latest; // producer only, always cleared before reclaim
}

- (instancetype)init {
    if ((self = [super init])) _deck = std::make_shared<Deck>();
    return self;
}

- (BOOL)openOutput:(NSString *)uid {
    if (uid.length == 0 || _monitor) return NO;
    auto monitor = std::make_unique<Monitor>();
    if (!monitor->open(_deck.get(), (__bridge CFStringRef)uid)) return NO;
    _monitor = std::move(monitor);
    return YES;
}

- (BOOL)outputRunning { return _monitor && _monitor->running(); }
- (void)closeOutput { _monitor.reset(); }

- (AVAudioSourceNode *)makeSource {
    auto deck = _deck;
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:2];
    return [[AVAudioSourceNode alloc] initWithFormat:format renderBlock:^OSStatus(BOOL *silent,
        const AudioTimeStamp *time, AVAudioFrameCount frames, AudioBufferList *out) {
        if (out->mNumberBuffers != 2) return kAudio_ParamError;
        auto *l = static_cast<float *>(out->mBuffers[0].mData);
        auto *r = static_cast<float *>(out->mBuffers[1].mData);
        if (!l || !r) return kAudio_ParamError;
        deck->render(l, r, frames);
        *silent = !deck->current;
        return noErr;
    }];
}

- (BOOL)queue:(NSArray<NSData *> *)layers levels:(NSArray<NSNumber *> *)levels
         pans:(NSArray<NSNumber *> *)pans fade:(double)seconds align:(BOOL)align {
    const NSUInteger size = layers.firstObject.length;
    if (!size || size % 4 || size > 12 * 4 * rate || !std::isfinite(seconds) ||
        layers.count != levels.count || layers.count != pans.count) return NO;
    auto scene = std::make_unique<Scene>(layers);
    scene->frames = unsigned(size / 4);
    scene->align = align;
    scene->epoch = _deck->epoch.load();
    scene->fade = std::max(96u, unsigned(std::clamp(seconds, 0., 120.) * rate));
    for (NSUInteger i = 0; i < layers.count; ++i) {
        if (layers[i].length != size) return NO;
        float pan = pans[i].floatValue, gain = levels[i].floatValue;
        if (!std::isfinite(pan) || !std::isfinite(gain)) return NO;
        auto &track = scene->tracks[i];
        track.data = static_cast<const int16_t *>(layers[i].bytes);
        track.left = std::clamp(1.f - pan, 0.f, 1.f);
        track.right = std::clamp(1.f + pan, 0.f, 1.f);
        track.requested = track.gain = track.destination = std::clamp(gain, 0.f, 1.f);
    }
    _latest = scene.release();
    delete _deck->pending.exchange(_latest);
    _deck->reclaim();
    return YES;
}

- (void)adjust:(NSArray<NSNumber *> *)levels {
    if (!_latest || levels.count != _latest->tracks.size()) return;
    for (NSUInteger i = 0; i < levels.count; ++i) {
        float gain = levels[i].floatValue;
        _latest->tracks[i].requested.store(std::isfinite(gain) ? std::clamp(gain, 0.f, 1.f) : 0.f);
    }
    _deck->reclaim();
}

- (void)silence {
    _latest = nullptr;
    _deck->epoch.fetch_add(1);
    delete _deck->pending.exchange(nullptr);
    _deck->reclaim();
}

- (NSUInteger)playhead { return _deck->position.load(std::memory_order_relaxed); }
@end
