// NxPoc: proof of concept for the nxnative-style iOS runtime, with no game content.
// Checks, on the device, under the signature that the installer (LCSign) applied:
//   1. code prepared at build time and embedded in __TEXT runs after vm_remap (no JIT)
//   2. a copy-on-write remap of an rw segment, as the loader does for a module's data
//   3. that the device refuses runtime code (MAP_JIT, RW->RX mprotect): never executed, only the return codes
//   4. effective entitlements and the embedded provisioning profile
//   5. memory available to the app (jetsam) and the largest virtual address reservation
//   6. Metal: device, GPU families, BC textures, Metal 4 availability, a triangle at up to 120 Hz
//   7. six threads synchronised with mutex/condvar
//   8. game controllers
// Everything goes to the screen and to Documents/poc_log.txt (visible in the Files app).
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <GameController/GameController.h>
#import <Security/Security.h>
#include <mach/mach.h>
#include <mach/vm_map.h>
#include <sys/mman.h>
#include <sys/sysctl.h>
#include <os/proc.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>

// Security.framework exports these on iOS, but the iOS SDK has no header for them.
typedef struct __SecTask *SecTaskRef;
extern SecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef entitlement, CFErrorRef *error);

// From embed.S: one 16 KiB page of code in __TEXT,__pocx0 and one page of data in the rw segment __POCW.
extern char poc_code_start[];
extern char poc_data_start[];

static NSMutableString *g_log;
static UITextView *g_text;

static void LOG(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void LOG(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"%@", s);
    @synchronized (g_log) { [g_log appendFormat:@"%@\n", s]; }
    NSString *doc = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    @synchronized (g_log) { [g_log writeToFile:[doc stringByAppendingPathComponent:@"poc_log.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil]; }
    dispatch_async(dispatch_get_main_queue(), ^{ if (g_text) { @synchronized (g_log) { g_text.text = [g_log copy]; } } });
}

// ---------- 1-3: embedded code, remap, refused runtime code ----------
static void test_code(void) {
    LOG(@"== 1. Embedded code via vm_remap (no JIT)");
    const vm_size_t PG = 0x4000;
    vm_address_t base = 0;
    kern_return_t kr = vm_allocate(mach_task_self(), &base, 2 * PG, VM_FLAGS_ANYWHERE);
    if (kr != KERN_SUCCESS) { LOG(@"FAIL vm_allocate %d", kr); return; }
    vm_address_t a = base; vm_prot_t cur = 0, max = 0;
    kr = vm_remap(mach_task_self(), &a, PG, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, mach_task_self(),
                  (vm_address_t)poc_code_start, FALSE, &cur, &max, VM_INHERIT_NONE);
    LOG(@"code remap kr=%d at=%#lx cur=%#x max=%#x", kr, (unsigned long)a, cur, max);
    if (kr == KERN_SUCCESS && (cur & VM_PROT_EXECUTE)) {
        int (*fn)(int) = (int (*)(int))a;
        int r = fn(1);
        LOG(@"%@ remapped code returned %d (expected 43)", r == 43 ? @"PASS" : @"FAIL", r);
    } else LOG(@"FAIL remapped page is not executable");

    LOG(@"== 2. Copy-on-write remap of the rw segment");
    a = base + PG; cur = max = 0;
    kr = vm_remap(mach_task_self(), &a, PG, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, mach_task_self(),
                  (vm_address_t)poc_data_start, TRUE, &cur, &max, VM_INHERIT_NONE);
    LOG(@"data remap kr=%d cur=%#x", kr, cur);
    if (kr == KERN_SUCCESS && (cur & VM_PROT_WRITE)) {
        volatile uint64_t *p = (volatile uint64_t *)a, orig = *(volatile uint64_t *)poc_data_start;
        uint64_t before = *p; *p = 0xdeadbeefcafef00dULL;
        LOG(@"%@ copy read %#llx, wrote; original still %#llx",
            (before == 0x1122334455667788ULL && *(volatile uint64_t *)poc_data_start == orig) ? @"PASS" : @"FAIL",
            (unsigned long long)before, (unsigned long long)*(volatile uint64_t *)poc_data_start);
    } else LOG(@"FAIL data remap not writable");

    LOG(@"== 3. Runtime code must be refused (nothing is executed)");
    void *j = mmap(NULL, PG, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0);
    LOG(@"MAP_JIT mmap: %@", j == MAP_FAILED ? [NSString stringWithFormat:@"refused (errno %d %s) - expected without JIT", errno, strerror(errno)] : @"ALLOWED (this signature grants JIT)");
    if (j != MAP_FAILED) munmap(j, PG);
    void *w = mmap(NULL, PG, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (w != MAP_FAILED) {
        memset(w, 0, PG);
        int rc = mprotect(w, PG, PROT_READ | PROT_EXEC);
        LOG(@"mprotect RW->RX: rc=%d errno=%d (%s); the page is never called", rc, rc ? errno : 0, rc ? strerror(errno) : "ok");
        munmap(w, PG);
    }
}

// ---------- 4: entitlements and profile ----------
static void test_entitlements(void) {
    LOG(@"== 4. Effective entitlements");
    SecTaskRef t = SecTaskCreateFromSelf(NULL);
    NSArray *keys = @[@"application-identifier", @"com.apple.developer.team-identifier", @"get-task-allow",
                      @"com.apple.developer.kernel.increased-memory-limit",
                      @"com.apple.developer.kernel.extended-virtual-addressing",
                      @"dynamic-codesigning", @"com.apple.security.cs.allow-jit"];
    for (NSString *k in keys) {
        CFTypeRef v = t ? SecTaskCopyValueForEntitlement(t, (__bridge CFStringRef)k, NULL) : NULL;
        LOG(@"  %@ = %@", k, v ? [(__bridge id)v description] : @"(absent)");
        if (v) CFRelease(v);
    }
    if (t) CFRelease(t);

    NSString *path = [[NSBundle mainBundle] pathForResource:@"embedded" ofType:@"mobileprovision"];
    NSData *d = path ? [NSData dataWithContentsOfFile:path] : nil;
    if (!d) { LOG(@"embedded.mobileprovision: absent"); return; }
    NSData *s = [@"<?xml" dataUsingEncoding:NSASCIIStringEncoding], *e = [@"</plist>" dataUsingEncoding:NSASCIIStringEncoding];
    NSRange r1 = [d rangeOfData:s options:0 range:NSMakeRange(0, d.length)];
    NSRange r2 = [d rangeOfData:e options:NSDataSearchBackwards range:NSMakeRange(0, d.length)];
    if (r1.location == NSNotFound || r2.location == NSNotFound) { LOG(@"profile: no plist found"); return; }
    NSData *pl = [d subdataWithRange:NSMakeRange(r1.location, NSMaxRange(r2) - r1.location)];
    NSDictionary *p = [NSPropertyListSerialization propertyListWithData:pl options:0 format:NULL error:nil];
    LOG(@"profile: name=%@ team=%@ expires=%@ allDevices(enterprise)=%@ devices=%lu",
        p[@"Name"], p[@"TeamName"], p[@"ExpirationDate"], p[@"ProvisionsAllDevices"] ?: @NO, (unsigned long)[p[@"ProvisionedDevices"] count]);
    NSDictionary *ent = p[@"Entitlements"];
    for (NSString *k in @[@"com.apple.developer.kernel.increased-memory-limit", @"com.apple.developer.kernel.extended-virtual-addressing", @"get-task-allow"])
        LOG(@"  profile allows %@ = %@", k, ent[k] ?: @"(absent)");
}

// ---------- 5: memory ----------
static void test_memory(void) {
    LOG(@"== 5. Memory");
    LOG(@"physical memory %.2f GB, available to this app (os_proc_available_memory) %.2f GB",
        NSProcessInfo.processInfo.physicalMemory / 1e9, os_proc_available_memory() / 1e9);
    const double gib[] = {1, 2, 4, 8, 12, 16, 16.5, 24, 32, 64};
    double best = 0;
    for (size_t i = 0; i < sizeof gib / sizeof *gib; i++) {
        size_t sz = (size_t)(gib[i] * 1073741824.0);
        void *p = mmap(NULL, sz, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (p == MAP_FAILED) { LOG(@"  reserve %.1f GiB: refused (errno %d)", gib[i], errno); continue; }
        best = gib[i]; munmap(p, sz);
    }
    LOG(@"largest PROT_NONE reservation: %.1f GiB (OoT profile reserves 16.5 GiB)", best);
}

// ---------- 7: threads ----------
static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cv = PTHREAD_COND_INITIALIZER;
static volatile int g_stop;
static long g_turn, g_count[6];
static void *worker(void *arg) {
    long me = (long)arg;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    pthread_mutex_lock(&g_mu);
    while (!g_stop) {
        while (!g_stop && g_turn % 6 != me) pthread_cond_wait(&g_cv, &g_mu);
        if (g_stop) break;
        g_count[me]++; g_turn++;
        pthread_cond_broadcast(&g_cv);
    }
    pthread_mutex_unlock(&g_mu);
    return NULL;
}
static void test_threads(void) {
    LOG(@"== 7. Six threads, mutex + condvar ping-pong for 2 s");
    pthread_t th[6];
    for (long i = 0; i < 6; i++) pthread_create(&th[i], NULL, worker, (void *)i);
    sleep(2);
    pthread_mutex_lock(&g_mu); g_stop = 1; pthread_cond_broadcast(&g_cv); pthread_mutex_unlock(&g_mu);
    for (int i = 0; i < 6; i++) pthread_join(th[i], NULL);
    LOG(@"%@ handoffs %ld (%.0f/s); per thread %ld %ld %ld %ld %ld %ld", g_turn > 0 ? @"PASS" : @"FAIL",
        g_turn, g_turn / 2.0, g_count[0], g_count[1], g_count[2], g_count[3], g_count[4], g_count[5]);
}

// ---------- 6: Metal ----------
@interface MetalView : UIView
@end
@implementation MetalView {
    id<MTLDevice> _dev; id<MTLCommandQueue> _q; id<MTLRenderPipelineState> _ps;
    CADisplayLink *_link; CFTimeInterval _t0; long _frames; int _reported;
}
+ (Class)layerClass { return [CAMetalLayer class]; }
- (instancetype)initWithFrame:(CGRect)f {
    if (!(self = [super initWithFrame:f])) return nil;
    LOG(@"== 6. Metal");
    _dev = MTLCreateSystemDefaultDevice();
    if (!_dev) { LOG(@"FAIL no Metal device"); return self; }
    NSMutableString *fam = [NSMutableString string];
    for (NSInteger v = 1001; v <= 1012; v++) if ([_dev supportsFamily:(MTLGPUFamily)v]) [fam appendFormat:@" Apple%ld", (long)(v - 1000)];
    LOG(@"device %@, families:%@, BC textures %@, Metal 4 queue API %@, max buffer %.1f GB, recommended working set %.2f GB",
        _dev.name, fam, _dev.supportsBCTextureCompression ? @"YES" : @"NO",
        [_dev respondsToSelector:NSSelectorFromString(@"newMTL4CommandQueue")] ? @"YES" : @"NO",
        _dev.maxBufferLength / 1e9, _dev.recommendedMaxWorkingSetSize / 1e9);
    _q = [_dev newCommandQueue];
    NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct V { float4 p [[position]]; float4 c; };\n"
        "vertex V vs(uint i [[vertex_id]], constant float &t [[buffer(0)]]) {\n"
        "  float2 P[3] = { float2(0, 0.7), float2(-0.6, -0.5), float2(0.6, -0.5) };\n"
        "  float s = sin(t), c = cos(t); float2 p = P[i];\n"
        "  V o; o.p = float4(p.x * c - p.y * s, p.x * s + p.y * c, 0, 1);\n"
        "  o.c = float4(i == 0, i == 1, i == 2, 1); return o; }\n"
        "fragment float4 fs(V v [[stage_in]]) { return v.c; }\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [_dev newLibraryWithSource:src options:nil error:&err];
    if (!lib) { LOG(@"FAIL shader compile: %@", err); return self; }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"vs"]; d.fragmentFunction = [lib newFunctionWithName:@"fs"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    _ps = [_dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!_ps) { LOG(@"FAIL pipeline: %@", err); return self; }
    CAMetalLayer *l = (CAMetalLayer *)self.layer;
    l.device = _dev; l.pixelFormat = MTLPixelFormatBGRA8Unorm; l.framebufferOnly = YES;
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    _link.preferredFrameRateRange = CAFrameRateRangeMake(60, 120, 120);
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    LOG(@"screen max %ld Hz; drawing a triangle at up to 120 Hz", (long)UIScreen.mainScreen.maximumFramesPerSecond);
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CAMetalLayer *l = (CAMetalLayer *)self.layer;
    l.contentsScale = UIScreen.mainScreen.nativeScale;
    l.drawableSize = CGSizeMake(self.bounds.size.width * l.contentsScale, self.bounds.size.height * l.contentsScale);
}
- (void)tick:(CADisplayLink *)link {
    if (!_ps) return;
    if (!_t0) _t0 = link.timestamp;
    id<CAMetalDrawable> dr = [(CAMetalLayer *)self.layer nextDrawable];
    if (!dr) return;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dr.texture; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0.05, 0.05, 0.1, 1); rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [_q commandBuffer];
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    float t = (float)(link.timestamp - _t0);
    [e setRenderPipelineState:_ps]; [e setVertexBytes:&t length:sizeof t atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [e endEncoding];
    [cb presentDrawable:dr]; [cb commit];
    _frames++;
    if (!_reported && t >= 5.0) { _reported = 1; LOG(@"%@ Metal: %ld frames in %.2f s = %.1f fps", _frames > 0 ? @"PASS" : @"FAIL", _frames, t, _frames / t); }
}
@end

// ---------- app ----------
@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end
@implementation AppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts {
    g_log = [NSMutableString string];
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIViewController *vc = [UIViewController new];
    MetalView *mv = [[MetalView alloc] initWithFrame:self.window.bounds];
    mv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    vc.view = mv;
    g_text = [[UITextView alloc] initWithFrame:CGRectInset(self.window.bounds, 20, 20)];
    g_text.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    g_text.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55]; g_text.textColor = UIColor.whiteColor;
    g_text.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular]; g_text.editable = NO;
    [mv addSubview:g_text];
    self.window.rootViewController = vc;
    [self.window makeKeyAndVisible];

    UIDevice *dev = UIDevice.currentDevice;
    char model[64] = {0}; size_t ml = sizeof model; sysctlbyname("hw.machine", model, &ml, NULL, 0);
    LOG(@"NxPoc 0.1 - %s, %@ %@, thermal state %ld", model, dev.systemName, dev.systemVersion, (long)NSProcessInfo.processInfo.thermalState);
    LOG(@"bundle %@", NSBundle.mainBundle.bundleIdentifier);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        test_code();
        test_entitlements();
        test_memory();
        test_threads();
        LOG(@"== 8. Controllers: %lu connected (connect one before opening the app to test)", (unsigned long)GCController.controllers.count);
        for (GCController *c in GCController.controllers) LOG(@"  %@ (%@)", c.vendorName, c.productCategory);
        LOG(@"== done; log saved to Documents/poc_log.txt (Files app > On My iPhone > NxPoc)");
    });
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class])); }
}
