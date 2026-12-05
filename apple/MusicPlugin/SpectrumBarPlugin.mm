//
// SpectrumBarPlugin.mm
//
// Apple Music / iTunes Visual Plugin powered by MScopes' shared VizCore engine
// (EffectHost + built-in presets + Picture looks + Metal presentation).
//
// Controls inside Music's visualizer view:
//   Space / R   — next random preset
//   ← / →       — previous / next preset
//   L           — next Picture look
//   I           — toggle diagnostics HUD
//
// Compiled as Objective-C++ with manual reference counting (no ARC), matching
// the C-struct-holds-ObjC-pointer style of the Apple SDK sample.
//

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <os/log.h>
#include <string.h>
#include <math.h>
#include <algorithm>
#include <cstdlib>
#include <new>
#include <string>

#include "iTunesVisualAPI.h"   // pulls in iTunesAPI.h
#include "VizFrame.h"          // shared core data model
#include "BeatDetector.h"      // shared onset/BPM detector
#include "EffectHost.h"        // shared preset/effect engine
#include "Presets.h"           // built-in presets
#include "Picture.h"           // display-stage looks
#include "LineMode.h"          // drawQuality()
#include "GpuFx.h"             // Metal presentation
#import  "Renderer.h"          // CPU fallback renderer

// Namespaced ObjC class name to avoid load-time collisions with other visualizers.
#define WVSpikeView  MScopes_PluginView

// ---------------------------------------------------------------------------
//  Plugin identity
// ---------------------------------------------------------------------------
#define kPluginDisplayName   CFSTR("MScopes")
#define kPluginCreator       'WVsp'         // OSType identifying this plugin
#define kPluginPulseRateHz   120            // request data up to 120x/sec

static os_log_t gLog(void)
{
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("com.writea.viz.musicplugin", "plugin"); });
    return log;
}

@class WVSpikeView;

// ---------------------------------------------------------------------------
//  Per-instance plugin state (new'd; holds unretained/retained ObjC ptrs)
// ---------------------------------------------------------------------------
typedef struct SpikeData {
    void*           appCookie = nullptr;
    ITAppProcPtr    appProc = nullptr;

    NSView*         destView = nil;    // container view Music hands us (not retained)
    WVSpikeView*    subview = nil;     // our drawing view (retained)

    viz::VizFrame      frame;          // most recent analyzed frame (shared model)
    viz::BeatDetector  beat;           // onset/BPM detector fed by each pulse
    viz::EffectHost    host;           // shared preset/effect stack
    viz::EffectContext fxCtx;
    viz::PictureSettings pic;
    viz::LookTable     lookTable;
    int                presetIndex = 0;
    int                lookIndex = 0;
    float              beatLevel = 0.f;
    bool               showHUD = false;
    CFTimeInterval     osdUntil = 0;
    std::string        osdText;

    UInt32          renderTimeStampID = 0;
    uint64_t        pulseCount = 0;    // total pulse messages seen
    uint64_t        drawCount = 0;     // total rendered frames
    UInt8           peakSpectrum = 0;  // peak spectrum value in last pulse (0-255)
    bool            haveData = false;  // received at least one pulse
    bool            playing = false;   // Music reports playback active
    CFTimeInterval  lastPulseTime = 0; // CACurrentMediaTime of last pulse
    CFTimeInterval  lastDrawTime = 0;
    CFTimeInterval  activateTime = 0;  // when Activate happened
} SpikeData;

static void selectPreset(SpikeData* d, int idx, bool crossfade)
{
    const auto& presets = viz::builtinPresets();
    if (!d || presets.empty()) return;
    const int n = (int)presets.size();
    d->presetIndex = ((idx % n) + n) % n;
    if (crossfade) d->host.beginCrossfade(1.2);
    viz::applyPreset(d->host, presets[(size_t)d->presetIndex]);
    d->osdText = presets[(size_t)d->presetIndex].name;
    d->osdUntil = CACurrentMediaTime() + 2.2;
}

static void cycleLook(SpikeData* d)
{
    if (!d) return;
    const auto& names = viz::lookNames();
    if (names.empty()) return;
    d->lookIndex = (d->lookIndex + 1) % (int)names.size();
    if (d->lookIndex == 0) {
        d->pic.look = nullptr;
    } else {
        viz::buildLook(d->lookIndex, d->lookTable);
        d->pic.look = &d->lookTable;
    }
    d->osdText = "Look: " + names[(size_t)d->lookIndex];
    d->osdUntil = CACurrentMediaTime() + 2.2;
}

// ---------------------------------------------------------------------------
//  Drawing view (Metal CAMetalLayer with CoreGraphics fallback)
// ---------------------------------------------------------------------------
@interface WVSpikeView : NSView
{
    SpikeData*     _data;
    NSTimer*       _timer;
    CAMetalLayer*  _metalLayer;   // non-owning pointer to self.layer when Metal is active
    CATextLayer*   _osdLayer;     // non-owning pointer to sublayer
}
@property(nonatomic, assign) SpikeData* data;
- (void)stopAnimating;
@end

@implementation WVSpikeView

@synthesize data = _data;

- (CALayer *)makeBackingLayer
{
    if (viz::gpu::available()) {
        CAMetalLayer* ml = [CAMetalLayer layer];
        ml.device = (__bridge id<MTLDevice>)viz::gpu::metalDevice();
        ml.pixelFormat = MTLPixelFormatBGRA8Unorm;
        ml.framebufferOnly = YES;
        ml.opaque = YES;
        ml.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
        _metalLayer = ml;
        return ml;
    }
    CALayer* l = [CALayer layer];
    l.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    return l;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if (self) {
        self.wantsLayer = YES;
        // Drive our own animation clock (~60fps). Pulse arrival is independent.
        _timer = [NSTimer timerWithTimeInterval:1.0/60.0
                                         target:self
                                       selector:@selector(tick:)
                                       userInfo:nil
                                        repeats:YES];
        [[NSRunLoop currentRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
    }
    return self;
}

- (BOOL)acceptsFirstResponder { return YES; }

- (void)keyDown:(NSEvent *)event
{
    SpikeData* d = _data;
    if (!d) { [super keyDown:event]; return; }
    switch (event.keyCode) {
        case 124: selectPreset(d, d->presetIndex + 1, true); return;   // →
        case 123: selectPreset(d, d->presetIndex - 1, true); return;   // ←
        case 49: {                                                      // Space: random
            const int n = (int)viz::builtinPresets().size();
            if (n > 1) {
                int pick = std::rand() % n;
                if (pick == d->presetIndex) pick = (pick + 1) % n;
                selectPreset(d, pick, true);
            }
            return;
        }
        default: break;
    }
    NSString* ch = [[event charactersIgnoringModifiers] lowercaseString];
    if ([ch isEqualToString:@"r"]) {
        const int n = (int)viz::builtinPresets().size();
        if (n > 1) {
            int pick = std::rand() % n;
            if (pick == d->presetIndex) pick = (pick + 1) % n;
            selectPreset(d, pick, true);
        }
        return;
    }
    if ([ch isEqualToString:@"l"]) { cycleLook(d); return; }
    if ([ch isEqualToString:@"i"]) { d->showHUD = !d->showHUD; return; }
    [super keyDown:event];
}

// The run loop retains the timer and the timer retains us (its target), so a
// plain -release would never dealloc us and the timer would keep firing on an
// orphaned view. Deactivate calls this first to break the cycle.
- (void)stopAnimating
{
    [_timer invalidate];
    _timer = nil;
    _osdLayer = nil;
    _metalLayer = nil;
}

- (void)dealloc
{
    [self stopAnimating];
    [super dealloc];
}

- (BOOL)isOpaque { return YES; }             // opaque: Music won't waste time drawing behind us

- (void)updateOverlay:(SpikeData*)d now:(CFTimeInterval)now
{
    const bool wantOsd = d->showHUD || (!d->osdText.empty() && now < d->osdUntil);
    if (!wantOsd) {
        if (_osdLayer) _osdLayer.hidden = YES;
        return;
    }
    if (!_osdLayer) {
        CATextLayer* tl = [CATextLayer layer];
        tl.font = (__bridge CFTypeRef)[NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightMedium];
        tl.fontSize = 12;
        CGColorRef fg = CGColorCreateGenericGray(1.0, 0.88);
        tl.foregroundColor = fg;
        CGColorRelease(fg);
        tl.anchorPoint = CGPointMake(0, 1);
        tl.contentsScale = self.window ? self.window.backingScaleFactor : 2.0;
        [self.layer addSublayer:tl];
        _osdLayer = tl;
    }
    _osdLayer.hidden = NO;
    NSString* text = nil;
    if (d->showHUD) {
        const auto& presets = viz::builtinPresets();
        const char* pname = (d->presetIndex >= 0 && (size_t)d->presetIndex < presets.size())
            ? presets[(size_t)d->presetIndex].name.c_str() : "?";
        text = [NSString stringWithFormat:@"MScopes · %s · %.0f BPM · pulses %llu · [←/→ Space L I]",
                pname, d->frame.bpm, (unsigned long long)d->pulseCount];
    } else {
        text = [NSString stringWithUTF8String:d->osdText.c_str()];
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _osdLayer.string = text;
    _osdLayer.frame = CGRectMake(14, self.bounds.size.height - 12, self.bounds.size.width - 28, 20);
    [CATransaction commit];
}

- (void)tick:(NSTimer*)t
{
    (void)t;
    SpikeData* d = _data;
    if (!d) return;

    if (!_metalLayer) {
        [self setNeedsDisplay:YES];
        return;
    }

    const NSRect b = self.bounds;
    if (b.size.width < 2 || b.size.height < 2) return;
    const CGFloat scale = self.window ? self.window.backingScaleFactor : 2.0;
    const CGSize px = CGSizeMake(std::round(b.size.width * scale), std::round(b.size.height * scale));
    if (!CGSizeEqualToSize(_metalLayer.drawableSize, px)) {
        _metalLayer.contentsScale = scale;
        _metalLayer.drawableSize = px;
    }

    const CFTimeInterval now = CACurrentMediaTime();
    const double dt = d->lastDrawTime > 0 ? std::clamp(now - d->lastDrawTime, 1.0 / 240.0, 1.0 / 20.0) : (1.0 / 60.0);
    d->lastDrawTime = now;
    d->drawCount++;
    d->frame.frameIndex = d->drawCount;

    // Render at up to 960px on the long edge for effortless 60 fps inside Music.
    const double aspect = b.size.width / b.size.height;
    int rw = aspect >= 1.0 ? std::min((int)px.width, 960) : std::max(64, (int)std::lround(std::min((int)px.height, 960) * aspect));
    int rh = aspect >= 1.0 ? std::max(64, (int)std::lround(rw / aspect)) : std::min((int)px.height, 960);
    d->host.resize(rw, rh);

    viz::drawQuality().smooth = true;
    viz::drawQuality().widthScale = (float)rw / (float)std::max(1.0, (double)b.size.width);
    viz::drawQuality().hdr = false;

    d->fxCtx.dt = dt;
    d->fxCtx.time += dt;
    d->fxCtx.frame = d->drawCount;
    const float halfMax = (float)std::max(rw, rh) * 0.5f;
    d->fxCtx.coordSX = halfMax;
    d->fxCtx.coordSY = halfMax;

    d->host.renderFrame(d->frame, d->fxCtx);

    d->beatLevel = d->frame.beat ? 1.f : d->beatLevel * 0.85f;
    d->pic.beat = d->beatLevel;
    d->pic.bass = std::min(1.f, d->frame.bass * 1.6f);
    d->pic.frame = (uint32_t)d->drawCount;
    viz::gpu::present(d->host.current(), (__bridge void*)_metalLayer, d->pic);

    [self updateOverlay:d now:now];
}

- (void)drawRect:(NSRect)dirtyRect
{
    (void)dirtyRect;
    if (_metalLayer) return;
    SpikeData* d = _data;
    const NSRect b = self.bounds;
    if (!d) {
        [[NSColor blackColor] setFill];
        NSRectFill(b);
        return;
    }
    d->drawCount++;
    d->frame.frameIndex = d->drawCount;
    viz::DrawVisual(d->frame, b);
}
@end

// ---------------------------------------------------------------------------
//  Registration helpers
// ---------------------------------------------------------------------------
static void GetVisualName(ITUniStr255 name)
{
    CFIndex length = CFStringGetLength(kPluginDisplayName);
    if (length > 255) length = 255;
    name[0] = (UniChar)length;
    CFStringGetCharacters(kPluginDisplayName, CFRangeMake(0, length), &name[1]);
}

static OptionBits GetVisualOptions(void)
{
    // 2D CoreGraphics subview → NOT kVisualUsesOnly3D.
    return kVisualUsesSubview | kVisualWantsIdleMessages;
}

// ---------------------------------------------------------------------------
//  Per-message handler
// ---------------------------------------------------------------------------
static OSStatus VisualPluginHandler(OSType message, VisualPluginMessageInfo* messageInfo, void* refCon)
{
    SpikeData* d = (SpikeData*)refCon;
    OSStatus status = noErr;

    switch (message) {
        case kVisualPluginInitMessage: {
            d = new (std::nothrow) SpikeData();   // value-inits (constructs VizFrame + EffectHost)
            if (!d) { status = memFullErr; break; }
            d->appCookie = messageInfo->u.initMessage.appCookie;
            d->appProc   = messageInfo->u.initMessage.appProc;
            d->host.resize(640, 360);
            selectPreset(d, 0, false);
            messageInfo->u.initMessage.refCon = (void*)d;
            os_log(gLog(), "INIT: plugin instance created %p", (void*)d);
            break;
        }

        case kVisualPluginCleanupMessage: {
            os_log(gLog(), "CLEANUP: instance %p (pulses=%llu draws=%llu)",
                   (void*)d, d ? (unsigned long long)d->pulseCount : 0,
                   d ? (unsigned long long)d->drawCount : 0);
            if (d && d->subview) {
                d->subview.data = nil;
                [d->subview stopAnimating];
                [d->subview removeFromSuperview];
                [d->subview release];
                d->subview = nil;
            }
            delete d;   // safe on nullptr
            break;
        }

        case kVisualPluginEnableMessage:
        case kVisualPluginDisableMessage:
        case kVisualPluginIdleMessage:
            break;

        case kVisualPluginActivateMessage: {
            if (!d) { status = paramErr; break; }
            if (d->subview) {
                d->subview.data = nil;
                [d->subview stopAnimating];
                [d->subview removeFromSuperview];
                [d->subview release];
                d->subview = nil;
            }
            NSView* container = (NSView*)messageInfo->u.activateMessage.view;  // NSOpenGLView* -> NSView*
            d->destView = container;
            d->activateTime = CACurrentMediaTime();
            d->haveData = false;

            WVSpikeView* v = [[WVSpikeView alloc] initWithFrame:[container bounds]];
            v.data = d;
            [v setAutoresizingMask:(NSViewWidthSizable | NSViewHeightSizable)];
            [container addSubview:v];
            d->subview = v;   // retained (alloc)
            os_log(gLog(), "ACTIVATE: view=%p bounds=%.0fx%.0f",
                   (void*)container, [container bounds].size.width, [container bounds].size.height);
            break;
        }

        case kVisualPluginDeactivateMessage: {
            os_log(gLog(), "DEACTIVATE: instance %p", (void*)d);
            if (d && d->subview) {
                d->subview.data = nil;
                [d->subview stopAnimating];      // invalidate timer → break retain cycle
                [d->subview removeFromSuperview];
                [d->subview release];
                d->subview = nil;
            }
            if (d) {
                d->destView = nil;
                d->playing = false;
                d->lastDrawTime = 0;
                d->host.trimMemory();
                viz::gpu::releaseScratch();
            }
            break;
        }

        case kVisualPluginFrameChangedMessage:
        case kVisualPluginWindowChangedMessage:
            // subview autoresizes; nothing to do.
            break;

        case kVisualPluginPulseMessage: {
            if (!d) break;
            const RenderVisualData* rd = messageInfo->u.pulseMessage.renderData;
            d->pulseCount++;
            d->renderTimeStampID = messageInfo->u.pulseMessage.timeStampID;
            d->lastPulseTime = CACurrentMediaTime();
            if (rd) {
                // Convert Music's UInt8 RenderVisualData into the shared float VizFrame.
                viz::VizFrame& f = d->frame;
                f.numSpectrumChannels = rd->numSpectrumChannels;
                f.numWaveformChannels = rd->numWaveformChannels;
                const int sch = rd->numSpectrumChannels < viz::kMaxChannels ? rd->numSpectrumChannels : viz::kMaxChannels;
                const int wch = rd->numWaveformChannels < viz::kMaxChannels ? rd->numWaveformChannels : viz::kMaxChannels;
                for (int ch = 0; ch < viz::kMaxChannels; ++ch) {
                    for (int i = 0; i < viz::kSpectrumBins; ++i)
                        f.spectrum[ch][i] = (ch < sch) ? rd->spectrumData[ch][i] / 255.0f : 0.f;
                    for (int i = 0; i < viz::kWaveformSamples; ++i)
                        f.waveform[ch][i] = (ch < wch) ? ((float)rd->waveformData[ch][i] - 128.f) / 128.f : 0.f;
                }
                f.computeBands();
                CFTimeInterval tNow = CACurrentMediaTime();
                double dt = d->haveData ? (tNow - f.time) : (1.0 / 60.0);
                f.time = tNow;
                // Music's spectrum is already log-ish 0..1, so ratios are
                // compressed: a more sensitive setting + higher floor.
                d->beat.sensitivity  = 1.5f;
                d->beat.silenceFloor = 0.02f;
                f.beat      = d->beat.process(f.bass, dt);
                f.bpm       = d->beat.bpm();
                f.beatPhase = d->beat.beatPhase();
                d->haveData = true;
                d->peakSpectrum = (UInt8)(f.peakSpectrum() * 255.0f + 0.5f);
            } else {
                d->frame.clear();
                d->peakSpectrum = 0;
            }
            // Log once per ~second to prove real data without flooding.
            if (d->pulseCount == 1 || (d->pulseCount % kPluginPulseRateHz) == 0) {
                os_log(gLog(),
                       "PULSE #%llu ts=%u specCh=%d waveCh=%d peakSpec=%d (rd=%p)",
                       (unsigned long long)d->pulseCount,
                       (unsigned)d->renderTimeStampID,
                       rd ? (int)rd->numSpectrumChannels : -1,
                       rd ? (int)rd->numWaveformChannels : -1,
                       (int)d->peakSpectrum, (const void*)rd);
            }
            break;
        }

        case kVisualPluginPlayMessage:
            if (d) d->playing = true;
            os_log(gLog(), "PLAY");
            break;

        case kVisualPluginStopMessage:
            if (d) { d->playing = false; d->frame.clear(); }
            os_log(gLog(), "STOP");
            break;

        case kVisualPluginChangeTrackMessage:
        case kVisualPluginSetPositionMessage:
        case kVisualPluginCoverArtMessage:
        case kVisualPluginConfigureMessage:
            if (d) selectPreset(d, d->presetIndex + 1, true);
            break;

        default:
            status = unimpErr;
            break;
    }
    return status;
}

static OSStatus RegisterVisualPlugin(PluginMessageInfo* messageInfo)
{
    PlayerMessageInfo playerMessageInfo;
    memset(&playerMessageInfo.u.registerVisualPluginMessage, 0,
           sizeof(playerMessageInfo.u.registerVisualPluginMessage));

    PlayerRegisterVisualPluginMessage* reg = &playerMessageInfo.u.registerVisualPluginMessage;
    GetVisualName(reg->name);
    SetNumVersion(&reg->pluginVersion, 0, 1, developStage, 0);
    reg->options             = GetVisualOptions();
    reg->handler             = (VisualPluginProcPtr)VisualPluginHandler;
    reg->registerRefCon      = 0;
    reg->creator             = kPluginCreator;
    reg->pulseRateInHz       = kPluginPulseRateHz;
    reg->numWaveformChannels = 2;
    reg->numSpectrumChannels = 2;
    reg->minWidth            = 64;
    reg->minHeight           = 64;
    reg->maxWidth            = 0;
    reg->maxHeight           = 0;

    OSStatus status = PlayerRegisterVisualPlugin(messageInfo->u.initMessage.appCookie,
                                                 messageInfo->u.initMessage.appProc,
                                                 &playerMessageInfo);
    os_log(gLog(), "REGISTER: status=%d", (int)status);
    return status;
}

// ---------------------------------------------------------------------------
//  Bundle entry point — Music calls this by name after dlopen'ing the bundle.
// ---------------------------------------------------------------------------
extern "C" OSStatus iTunesPluginMainMachO(OSType message, PluginMessageInfo* messageInfo, void* refCon)
    __attribute__((visibility("default")));

extern "C" OSStatus iTunesPluginMainMachO(OSType message, PluginMessageInfo* messageInfo, void* refCon)
{
    (void)refCon;
    switch (message) {
        case kPluginInitMessage:    return RegisterVisualPlugin(messageInfo);
        case kPluginCleanupMessage: return noErr;
        default:                    return unimpErr;
    }
}
