#import "StudioBloom.h"
#import <CoreMIDI/CoreMIDI.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstring>
#include <memory>
#include <thread>
#include <vector>

namespace {
// Bus zero advances once per render cycle. In particular a second instrument
// or a second read of an AU's host blocks must never advance the clock twice.
struct Transport {
    static constexpr uint64_t initial = (120 << 16) | (4 << 8) | 4;
    std::atomic<uint64_t> requested{initial};
    std::atomic<uint32_t> meter{initial};
    std::atomic<double> beat{0}, sample{0};
    std::atomic<bool> changed{false};
    double rate = 48000;
    // Only the render thread touches the cursors.
    uint64_t previous = 0;
    double nextSample = 0, origin = 0, originBeat = 0;

    double position(uint64_t value) const {
        // Count integral frames from the last tempo change. Adding a
        // fractional beat per buffer eventually rounds just below a bar.
        return originBeat + (nextSample - origin) * (uint32_t(value) >> 16) / (60.0 * rate);
    }

    void begin(uint32_t frames) {
        const uint64_t next = requested.load(std::memory_order_acquire);
        if ((next >> 32) != (previous >> 32)) {
            nextSample = origin = originBeat = 0;
        } else if (uint32_t(next) >> 16 != uint32_t(previous) >> 16) {
            originBeat = position(previous);
            origin = nextSample;
        }
        changed.store(next != previous, std::memory_order_relaxed);
        previous = next;
        meter.store(uint32_t(next), std::memory_order_relaxed);
        beat.store(position(next), std::memory_order_relaxed);
        sample.store(nextSample, std::memory_order_relaxed);
        nextSample += frames;
    }
};
static_assert(std::atomic<double>::is_always_lock_free);

struct Instrument {
    __strong AUScheduleMIDIEventBlock target = nil;
    std::atomic<int> route{-1};
    std::atomic<unsigned> sending{0};
    std::array<std::atomic<bool>, 128> playing{};

    void emit(uint8_t status, uint8_t a, uint8_t b) {
        __unsafe_unretained AUScheduleMIDIEventBlock send = target;
        const uint8_t bytes[]{status, a, b};
        send(AUEventSampleTimeImmediate, 0, status == 0xD0 ? 2 : 3, bytes);
    }

    void receive(int slot, uint8_t status, uint8_t a, uint8_t b) {
        if ((route.load() & 255) != slot) return;
        sending.fetch_add(1);
        const int match = route.load();
        if ((match & 255) == slot) {
            if (status == 0x80 || status == 0x90 || status == 0xA0) {
                const int note = int(a) + (match >> 8) - 64;
                if (note >= 0 && note <= 127) {
                    if (status != 0xA0) playing[note].store(status == 0x90 && b);
                    emit(status, uint8_t(note), b);
                }
            } else { emit(status, a, b); }
        }
        sending.fetch_sub(1);
    }

    // Only the control thread changes routing. Stop accepting events before
    // flushing notes, including instruments which ignore All Notes Off.
    void change(int next, bool force = false) {
        if (!force && route.load() == next) return;
        if (route.exchange(-1) != -1) {
            while (sending.load()) std::this_thread::yield();
            emit(0xB0, 64, 0);
            for (int note = 0; note < 128; ++note) {
                if (playing[note].exchange(false)) emit(0x80, uint8_t(note), 0);
            }
            emit(0xB0, 123, 0);
            emit(0xE0, 0, 64);
            emit(0xB0, 11, 127);
        }
        route.store(next);
    }
};

struct Destinations {
    std::vector<Instrument> instruments;
    std::atomic<uint32_t> attacks{0};
    explicit Destinations(size_t count) : instruments(count) {}
    void receive(int slot, uint8_t status, uint8_t a, uint8_t b) {
        status &= 0xF0;
        if (status < 0x80 || status == 0xC0 || status == 0xF0 || a > 127 || b > 127) return;
        if (status == 0x90 && b) attacks.fetch_add(1, std::memory_order_relaxed);
        for (auto &instrument : instruments) instrument.receive(slot, status, a, b);
    }
};
}

@implementation KFStageRouter {
    std::shared_ptr<Destinations> _bank;
    std::shared_ptr<Transport> _clock;
    MIDIClientRef _client;
    MIDIPortRef _port;
    MIDIEndpointRef _endpoint;
}

- (nullable instancetype)initWithUnits:(NSArray<AUAudioUnit *> *)units {
    if ((self = [super init])) {
        auto bank = _bank = std::make_shared<Destinations>(units.count);
        for (NSUInteger i = 0; i < units.count; ++i) {
            auto &strip = bank->instruments[i];
            for (auto &key : strip.playing) key.store(false, std::memory_order_relaxed);
            strip.target = units[i].scheduleMIDIEventBlock;
            if (!strip.target) return nil;
        }
        _output = ^OSStatus(AUEventSampleTime, uint8_t, NSInteger length, const uint8_t *data) {
            if (length >= 3 && data != nullptr && (data[0] & 15) < 6)
                bank->receive(1 + (data[0] & 15), data[0], data[1], data[2]);
            return noErr;
        };
        const auto clock = _clock = std::make_shared<Transport>();
        _context = ^BOOL(double *tempo, double *top, NSInteger *bottom, double *beat,
                         NSInteger *offset, double *downbeat) {
            const auto value = clock->meter.load(std::memory_order_relaxed);
            const double bpm = value >> 16;
            const double position = clock->beat.load(std::memory_order_relaxed);
            const double bar = double((value >> 8) & 255) * 4 / (value & 255);
            if (tempo) *tempo = bpm;
            if (top) *top = (value >> 8) & 255;
            if (bottom) *bottom = value & 255;
            if (beat) *beat = position;
            if (offset) *offset = std::llround((std::ceil(position) - position) * 60 / bpm * clock->rate);
            if (downbeat) *downbeat = std::floor(position / bar) * bar;
            return YES;
        };
        _transport = ^BOOL(AUHostTransportStateFlags *flags, double *samples, double *start, double *end) {
            if (flags) {
                *flags = AUHostTransportStateMoving;
                if (clock->changed.load(std::memory_order_relaxed)) *flags |= AUHostTransportStateChanged;
            }
            if (samples) *samples = clock->sample.load(std::memory_order_relaxed);
            if (start) *start = 0;
            if (end) *end = 0;
            return YES;
        };
    }
    return self;
}

- (void)route:(NSInteger)index slot:(NSInteger)slot transpose:(NSInteger)semitones {
    if (index < 0 || size_t(index) >= _bank->instruments.size()) return;
    int next = slot < 0 || slot > 6 ? -1 : ((std::clamp(int(semitones), -60, 60) + 64) << 8) | int(slot);
    _bank->instruments[size_t(index)].change(next);
}

- (AVAudioSourceNode *)makeClock:(double)rate {
    const auto clock = _clock;
    clock->rate = rate;
    auto format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:2];
    return [[AVAudioSourceNode alloc] initWithFormat:format renderBlock:^OSStatus(BOOL *silent,
            const AudioTimeStamp *, AVAudioFrameCount frames, AudioBufferList *out) {
        clock->begin(frames);
        for (UInt32 i = 0; i < out->mNumberBuffers; ++i) {
            auto &buffer = out->mBuffers[i];
            if (buffer.mData) std::memset(buffer.mData, 0, buffer.mDataByteSize);
        }
        *silent = YES;
        return noErr;
    }];
}

- (void)clock:(NSInteger)bpm numerator:(NSInteger)top denominator:(NSInteger)bottom restart:(BOOL)restart {
    const uint64_t epoch = (_clock->requested.load() >> 32) + (restart ? 1 : 0);
    const uint32_t meter = (uint32_t(bpm) << 16) | (uint32_t(top) << 8) | uint32_t(bottom);
    _clock->requested.store((epoch << 32) | meter, std::memory_order_release);
}

- (uint32_t)attacks { return _bank->attacks.load(std::memory_order_relaxed); }

- (void)keyboard:(uint8_t)status first:(uint8_t)a second:(uint8_t)b {
    _bank->receive(0, status, a, b);
}

- (BOOL)attachKeyboard:(uint32_t)endpoint {
    [self detachKeyboard];
    if (!endpoint) return YES;
    if (MIDIClientCreateWithBlock(CFSTR("Keyframe Stage"), &_client, nil) != noErr) return NO;
    const auto bank = _bank;
    const OSStatus result = MIDIInputPortCreateWithProtocol(_client, CFSTR("Stage keyboard"),
        kMIDIProtocol_1_0, &_port, ^(const MIDIEventList *events, void *source) {
            const MIDIEventPacket *packet = &events->packet[0];
            constexpr uint8_t lengths[16] = {1,1,1,2,2,4,1,1,2,2,2,3,3,4,4,4};
            for (uint32_t p = 0; p < events->numPackets; ++p) {
                for (uint32_t i = 0; i < packet->wordCount;) {
                    const uint32_t word = packet->words[i];
                    if (word >> 28 == 2) {
                        const uint8_t status = uint8_t(word >> 16);
                        // Do not forward program changes or channel mode changes
                        // from an unrelated control surface to the sound bank.
                        const uint8_t a = uint8_t(word >> 8);
                        if ((status & 0xF0) != 0xB0 || a <= 120 || a == 123)
                            bank->receive(0, status, a, uint8_t(word));
                    }
                    i += lengths[word >> 28];
                }
                packet = MIDIEventPacketNext(packet);
            }
        });
    if (result != noErr || MIDIPortConnectSource(_port, endpoint, nullptr) != noErr) {
        [self detachKeyboard];
        return NO;
    }
    _endpoint = endpoint;
    return YES;
}

- (void)detachKeyboard {
    if (_port && _endpoint) MIDIPortDisconnectSource(_port, _endpoint);
    if (_port) MIDIPortDispose(_port);
    if (_client) MIDIClientDispose(_client);
    _port = _client = _endpoint = 0;
    [self releaseKeys];
}

- (void)releaseKeys {
    for (auto &strip : _bank->instruments) {
        const int route = strip.route.load();
        if (!(route & 255)) strip.change(route, true);
    }
}

- (void)panic {
    for (auto &strip : _bank->instruments) strip.change(-1, true);
}

- (void)dealloc {
    if (_bank && (_client || _port)) [self detachKeyboard];
}
@end
