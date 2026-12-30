#import "FrameComposer.h"
#import "RoiConfig.h"
#import <Accelerate/Accelerate.h>
#import <math.h>

/// 1.5.0 放大窗合成实现（转正修复版）。
/// 关键：vImageAffineWarp 坐标系是「左下原点、Y向上、行向量左乘」：
///   x' = a*x + c*y + tx ;  y' = b*x + d*y + ty
/// 之前 1.4.0 把「左上原点/Y向下」量的矩阵直接喂进去，还叠了错误的基准系补偿，导致没转正。
/// 本版改为：先按实际帧比例把斜框三点/目标矩形三点换算到「左下系」，用三点解直接求仿射矩阵，
/// 数学与已验证的转正示范图逐像素一致（平均差 0.000）。
/// Y 平面用 vImageAffineWarpCG_Planar8；UV(CbCr 交织)拆两平面分别 warp 后交织回去。

// —— 基准几何（1224x689 采样帧）——
// 2.0.11：取景框中心/角度/宽度已移入 RoiConfig（运行时可自定义+持久化），默认即 1.6.0 定稿值
static const double kBaseW = 1224.0;
static const double kBaseH = 689.0;
static const double kWinRatio = 0.48;                      // 放大窗宽度占比（composeFrame 备用）
// 1.6.0 时间条：按源帧宽度分档固定坐标（摄像头OSD为固定像素，不随分辨率等比缩放）
//   4K档(w>=2000)：用户选定A框 (2920,2088)-(3676,2142) @真4K 3840×2160
//   720p档(w<2000)：用户选定E框 (915,677)-(1220,695) @1280×720
static const double kTb4KX0 = 2920.0, kTb4KY0 = 2088.0, kTb4KX1 = 3676.0, kTb4KY1 = 2142.0;
static const double kTb720X0 = 915.0, kTb720Y0 = 677.0, kTb720X1 = 1220.0, kTb720Y1 = 695.0;
static const double kTbScale = 1.6;

static inline size_t align16(size_t v) { return (v + 15u) & ~(size_t)15u; }

/// 左上原点/Y向下 -> 左下原点/Y向上（imageH 为平面高度）
static inline void ptToBottomLeft(double x, double y, double imageH, double *ox, double *oy) {
    *ox = x;
    *oy = imageH - 1.0 - y;
}

/// 三点对应求 vImage 仿射矩阵（左下系，行向量左乘）。
/// 解 (x,y) 使 [x y 1]*[[a,b,0],[c,d,0],[tx,ty,1]] = (qx,qy) 对三点成立。
/// 即 qx = a*x + c*y + tx ; qy = b*x + d*y + ty。
static void solveAffine3(double p0x, double p0y, double p1x, double p1y, double p2x, double p2y,
                         double q0x, double q0y, double q1x, double q1y, double q2x, double q2y,
                         vImage_CGAffineTransform *out) {
    // 三点解仿射闭式解（克莱姆法则），无迭代：
    //   det = x0(y1-y2)+x1(y2-y0)+x2(y0-y1)
    //   qx = a*x + c*y + tx ; qy = b*x + d*y + ty
    double det = p0x*(p1y-p2y) + p1x*(p2y-p0y) + p2x*(p0y-p1y);
    if (fabs(det) < 1e-12) det = 1e-12;
    double inv = 1.0 / det;
    out->a  = (q0x*(p1y-p2y) + q1x*(p2y-p0y) + q2x*(p0y-p1y)) * inv;
    out->c  = (p0x*(q1x-q2x) + p1x*(q2x-q0x) + p2x*(q0x-q1x)) * inv;
    out->tx = (p0x*(p1y*q2x-p2y*q1x) + p1x*(p2y*q0x-p0y*q2x) + p2x*(p0y*q1x-p1y*q0x)) * inv;
    out->b  = (q0y*(p1y-p2y) + q1y*(p2y-p0y) + q2y*(p0y-p1y)) * inv;
    out->d  = (p0x*(q1y-q2y) + p1x*(q2y-q0y) + p2x*(q0y-q1y)) * inv;
    out->ty = (p0x*(p1y*q2y-p2y*q1y) + p1x*(p2y*q0y-p0y*q2y) + p2x*(p0y*q1y-p1y*q0y)) * inv;
}

@implementation FrameComposer {
    int _srcW, _srcH;
    int _winW, _winH, _winX, _winY;
    vImage_CGAffineTransform _xfY, _xfUV;   // 左下系：源->放大窗（Y / UV）
    int _tbSX, _tbSY, _tbSW, _tbSH;
    int _tbW, _tbH, _tbDX, _tbDY;
    uint8_t *_srcCb, *_srcCr; size_t _srcCbRB;
    uint8_t *_tmpY, *_tmpCb, *_tmpCr, *_tmpUV; size_t _tmpYRB, _tmpCbRB;
    uint8_t *_tbY, *_tbCb, *_tbCr, *_tbUV; size_t _tbYRB, _tbCbRB;
    BOOL _prepared;

    // 2.0.9 PiP 独立放大帧（按档固定分辨率，含斜框转正放大 + 时间条，无全景）
    int _pipW, _pipH;                                  // 目标：4K→1920×1080，720p→1280×720
    vImage_CGAffineTransform _pipXfY, _pipXfUV;        // 源→放大帧（Y / UV）
    uint8_t *_pipY, *_pipCb, *_pipCr, *_pipUV; size_t _pipYRB, _pipCbRB;
    int _pipTbW, _pipTbH, _pipTbDX, _pipTbDY;          // 时间条在放大帧中的尺寸/位置（按视觉占比）
    uint8_t *_pipTbY, *_pipTbCb, *_pipTbCr, *_pipTbUV; size_t _pipTbYRB, _pipTbCbRB;

    // 2.0.11 运行时取景配置（主线程编辑，解码线程读，用 @synchronized 保护）
    RoiConfig *_config;
}

- (instancetype)init {
    if ((self = [super init])) {
        _config = [RoiConfig loadFromDefaults];
    }
    return self;
}

- (void)setConfig:(RoiConfig *)config {
    @synchronized (self) {
        _config = [config copy] ?: [RoiConfig defaultConfig];
        _prepared = NO;   // 下一帧 prepareForWidth 重算仿射矩阵
    }
}

- (void)dealloc { [self freeBuffers]; }

- (void)freeBuffers {
    free(_srcCb); free(_srcCr);
    free(_tmpY); free(_tmpCb); free(_tmpCr); free(_tmpUV);
    free(_tbY); free(_tbCb); free(_tbCr); free(_tbUV);
    _srcCb=_srcCr=_tmpY=_tmpCb=_tmpCr=_tmpUV=_tbY=_tbCb=_tbCr=_tbUV=NULL;
    // 2.0.9 PiP 放大帧缓冲
    free(_pipY); free(_pipCb); free(_pipCr); free(_pipUV);
    free(_pipTbY); free(_pipTbCb); free(_pipTbCr); free(_pipTbUV);
    _pipY=_pipCb=_pipCr=_pipUV=_pipTbY=_pipTbCb=_pipTbCr=_pipTbUV=NULL;
    _prepared = NO;
}

/// 计算 Y 平面（或 UV 平面，planeDiv=1 或 2）的左下系仿射矩阵。
/// 所有几何在基准系量好后按比例缩到实际帧，再转左下系三点解矩阵。
- (vImage_CGAffineTransform)affineForPlaneDiv:(double)div
                                       srcW:(double)w srcH:(double)h
                                       winW:(double)ww winH:(double)wh {
    double sx = w / kBaseW, sy = h / kBaseH;
    RoiConfig *cfg;
    @synchronized (self) { cfg = _config ?: [RoiConfig defaultConfig]; }
    // 斜框取景框三点（左上系，基准→实际帧，再按平面缩小）
    // 顶边方向由 cfg.angle 决定，左边与之正交（默认 ≈18.91°，复现 1.6.0 定稿斜框）
    double ux = cos(cfg.angle), uy = sin(cfg.angle);
    double vx = -uy, vy = ux;
    double au = (cfg.specW / 2.0) * sx / div;
    double av = (cfg.specW * 9.0/16.0 / 2.0) * sy / div;
    double cx = cfg.cx * sx / div, cy = cfg.cy * sy / div;
    double P[3][2] = {
        { cx - ux*au - vx*av, cy - uy*au - vy*av },  // TL
        { cx + ux*au - vx*av, cy + uy*au - vy*av },  // TR
        { cx - ux*au + vx*av, cy - uy*au + vy*av }   // BL
    };
    // 目标矩形三点（左上系，平面尺寸）—— UV 平面宽高也是一半
    ww /= div; wh /= div;
    double Q[3][2] = { { 0, 0 }, { ww, 0 }, { 0, wh } };
    // 转左下系
    double pl[3][2], ql[3][2];
    for (int i = 0; i < 3; i++) {
        ptToBottomLeft(P[i][0], P[i][1], h/div, &pl[i][0], &pl[i][1]);
        ptToBottomLeft(Q[i][0], Q[i][1], wh,   &ql[i][0], &ql[i][1]);
    }
    vImage_CGAffineTransform xf = { 1, 0, 0, 1, 0, 0 };
    solveAffine3(pl[0][0],pl[0][1], pl[1][0],pl[1][1], pl[2][0],pl[2][1],
                 ql[0][0],ql[0][1], ql[1][0],ql[1][1], ql[2][0],ql[2][1], &xf);
    return xf;
}

- (void)prepareForWidth:(int)w height:(int)h {
    if (_prepared && w == _srcW && h == _srcH) return;
    [self freeBuffers];
    _srcW = w; _srcH = h;

    int winW = (int)lround(kBaseW * kWinRatio * ((double)w / kBaseW));
    winW &= ~1; if (winW < 16) winW = 16;
    int winH = (int)lround(winW * 9.0 / 16.0);
    winH &= ~1; if (winH < 16) winH = 16;
    _winW = winW; _winH = winH;
    _winX = ((int)lround(w * 0.02)) & ~1;
    _winY = (h - winH - (int)lround(h * 0.02)) & ~1;
    if (_winX < 0) _winX = 0;
    if (_winY < 0) _winY = 0;

    // 左下系仿射：Y 平面 div=1，UV 平面 div=2
    _xfY  = [self affineForPlaneDiv:1.0 srcW:(double)w srcH:(double)h winW:(double)winW winH:(double)winH];
    _xfUV = [self affineForPlaneDiv:2.0 srcW:(double)w srcH:(double)h winW:(double)winW winH:(double)winH];

    double sy = (double)h / kBaseH;
    // 时间条分档：按实际帧宽选固定像素坐标，不做等比缩放（OSD字号不随分辨率等比变化）
    double bx0, by0, bx1, by1;
    if (w >= 2000) {              // 4K档（2844×1600，用户选A）
        bx0 = kTb4KX0;  by0 = kTb4KY0;  bx1 = kTb4KX1;  by1 = kTb4KY1;
    } else {                      // 720p档（1280×720，用户选E）
        bx0 = kTb720X0; by0 = kTb720Y0; bx1 = kTb720X1; by1 = kTb720Y1;
    }
    _tbSX = (int)lround(bx0);
    _tbSY = (int)lround(by0);
    _tbSW = (int)lround(bx1 - bx0);
    _tbSH = (int)lround(by1 - by0);
    // 越界保护：坐标超出帧则清零源尺寸，禁用时间条（不截到画面外）
    if (_tbSX < 0 || _tbSY < 0 || _tbSX + _tbSW > w || _tbSY + _tbSH > h) {
        _tbSW = _tbSH = 0;
    }
    _tbW = (int)lround(_tbSW * kTbScale);
    _tbH = (int)lround(_tbSH * kTbScale);
    if (_tbW > _winW - 4) _tbW = _winW - 4;
    if (_tbH > _winH - 4) _tbH = _winH - 4;
    _tbDX = (_winW - _tbW) / 2;
    _tbDY = _winH - _tbH - (int)lround(3 * sy);

    _srcCbRB = align16((size_t)(w/2));
    _srcCb = (uint8_t *)malloc(_srcCbRB * (size_t)(h/2));
    _srcCr = (uint8_t *)malloc(_srcCbRB * (size_t)(h/2));

    _tmpYRB = align16((size_t)_winW);
    _tmpY = (uint8_t *)malloc(_tmpYRB * (size_t)_winH);
    _tmpCbRB = align16((size_t)(_winW/2));
    _tmpCb = (uint8_t *)malloc(_tmpCbRB * (size_t)(_winH/2));
    _tmpCr = (uint8_t *)malloc(_tmpCbRB * (size_t)(_winH/2));
    _tmpUV = (uint8_t *)malloc((size_t)_winW * (size_t)(_winH/2));

    _tbYRB = align16((size_t)_tbW);
    _tbY = (uint8_t *)malloc(_tbYRB * (size_t)_tbH);
    _tbCbRB = align16((size_t)(_tbW/2));
    _tbCb = (uint8_t *)malloc(_tbCbRB * (size_t)(_tbH/2));
    _tbCr = (uint8_t *)malloc(_tbCbRB * (size_t)(_tbH/2));
    _tbUV = (uint8_t *)malloc((size_t)_tbW * (size_t)(_tbH/2));

    // 2.0.9：PiP 独立放大帧，目标分辨率按档固定（4K→1920×1080，720p→1280×720，均16:9）。
    // 斜框三点映射到整个放大帧矩形，放大倍率由目标尺寸自动决定（4K≈2.0×，720p≈4.0×）。
    _pipW = (w >= 2000) ? 1920 : 1280;
    _pipH = (w >= 2000) ? 1080 : 720;
    _pipXfY  = [self affineForPlaneDiv:1.0 srcW:(double)w srcH:(double)h winW:(double)_pipW winH:(double)_pipH];
    _pipXfUV = [self affineForPlaneDiv:2.0 srcW:(double)w srcH:(double)h winW:(double)_pipW winH:(double)_pipH];
    // 时间条按视觉占比随放大帧等比放大（原在 _winW×_winH 里的占比 → 放大帧）
    if (_winW > 0 && _winH > 0 && _tbW > 0 && _tbH > 0) {
        _pipTbW = (int)lround((double)_pipW * _tbW / _winW) & ~1;
        _pipTbH = (int)lround((double)_pipH * _tbH / _winH) & ~1;
    } else {
        _pipTbW = _pipTbH = 0;
    }
    if (_pipTbW < 4) _pipTbW = 4;
    if (_pipTbH < 4) _pipTbH = 4;
    _pipTbDX = (_pipW - _pipTbW) / 2;
    _pipTbDY = _pipH - _pipTbH - (int)lround(3 * sy);

    _pipYRB = align16((size_t)_pipW);
    _pipY = (uint8_t *)malloc(_pipYRB * (size_t)_pipH);
    _pipCbRB = align16((size_t)(_pipW/2));
    _pipCb = (uint8_t *)malloc(_pipCbRB * (size_t)(_pipH/2));
    _pipCr = (uint8_t *)malloc(_pipCbRB * (size_t)(_pipH/2));
    _pipUV = (uint8_t *)malloc((size_t)_pipW * (size_t)(_pipH/2));
    _pipTbYRB = align16((size_t)_pipTbW);
    _pipTbY = (uint8_t *)malloc(_pipTbYRB * (size_t)_pipTbH);
    _pipTbCbRB = align16((size_t)(_pipTbW/2));
    _pipTbCb = (uint8_t *)malloc(_pipTbCbRB * (size_t)(_pipTbH/2));
    _pipTbCr = (uint8_t *)malloc(_pipTbCbRB * (size_t)(_pipTbH/2));
    _pipTbUV = (uint8_t *)malloc((size_t)_pipTbW * (size_t)(_pipTbH/2));

    if (!_srcCb || !_srcCr || !_tmpY || !_tmpCb || !_tmpCr || !_tmpUV ||
        !_tbY || !_tbCb || !_tbCr || !_tbUV ||
        !_pipY || !_pipCb || !_pipCr || !_pipUV ||
        !_pipTbY || !_pipTbCb || !_pipTbCr || !_pipTbUV) {
        [self freeBuffers];
        return;
    }
    _prepared = YES;
}

static void deinterleave_uv(const uint8_t *uv, size_t uvRB, uint8_t *cb, size_t cbRB,
                            uint8_t *cr, int pairsW, int rows) {
    for (int r = 0; r < rows; r++) {
        const uint8_t *row = uv + (size_t)r * uvRB;
        uint8_t *cbRow = cb + (size_t)r * cbRB;
        uint8_t *crRow = cr + (size_t)r * cbRB;
        for (int c = 0; c < pairsW; c++) { cbRow[c] = row[2*c]; crRow[c] = row[2*c+1]; }
    }
}

static void interleave_uv(const uint8_t *cb, size_t cbRB, const uint8_t *cr,
                          uint8_t *uv, size_t uvRB, int pairsW, int rows) {
    for (int r = 0; r < rows; r++) {
        uint8_t *row = uv + (size_t)r * uvRB;
        const uint8_t *cbRow = cb + (size_t)r * cbRB;
        const uint8_t *crRow = cr + (size_t)r * cbRB;
        for (int c = 0; c < pairsW; c++) { row[2*c] = cbRow[c]; row[2*c+1] = crRow[c]; }
    }
}

- (CVPixelBufferRef)composeFrame:(CVPixelBufferRef)src {
    if (!src || !_prepared) return NULL;
    int w = (int)CVPixelBufferGetWidth(src), h = (int)CVPixelBufferGetHeight(src);
    if (w != _srcW || h != _srcH) [self prepareForWidth:w height:h];
    if (!_prepared) return NULL;

    NSDictionary *attrs = @{
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey:
            @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    };
    CVPixelBufferRef dst = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            (__bridge CFDictionaryRef)attrs, &dst) != kCVReturnSuccess || !dst)
        return NULL;

    if (CVPixelBufferLockBaseAddress(src, 0) != kCVReturnSuccess ||
        CVPixelBufferLockBaseAddress(dst, 0) != kCVReturnSuccess) {
        CVPixelBufferRelease(dst); return NULL;
    }

    uint8_t *sY = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(src, 0);
    uint8_t *sUV = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(src, 1);
    uint8_t *dY = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, 0);
    uint8_t *dUV = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, 1);
    size_t sYRB = CVPixelBufferGetBytesPerRowOfPlane(src, 0);
    size_t sUVRB = CVPixelBufferGetBytesPerRowOfPlane(src, 1);
    size_t dYRB = CVPixelBufferGetBytesPerRowOfPlane(dst, 0);
    size_t dUVRB = CVPixelBufferGetBytesPerRowOfPlane(dst, 1);

    // 1) 全景照常：整帧拷贝
    for (int r = 0; r < h; r++) memcpy(dY + (size_t)r*dYRB, sY + (size_t)r*sYRB, (size_t)w);
    for (int r = 0; r < h/2; r++) memcpy(dUV + (size_t)r*dUVRB, sUV + (size_t)r*sUVRB, (size_t)w);

    // 2) 拆源 UV -> Cb/Cr
    deinterleave_uv(sUV, sUVRB, _srcCb, _srcCbRB, _srcCr, w/2, h/2);

    // 3) 放大窗：Y/Cb/Cr 分别 vImageAffineWarpCG（左下系矩阵）
    vImage_Buffer sYBuf = { sY, (size_t)h, (size_t)w, sYRB };
    vImage_Buffer tYBuf = { _tmpY, (size_t)_winH, (size_t)_winW, _tmpYRB };
    vImageAffineWarpCG_Planar8(&sYBuf, &tYBuf, NULL, &_xfY, 16,
                               kvImageBackgroundColorFill | kvImageHighQualityResampling);

    vImage_Buffer sCbBuf = { _srcCb, (size_t)(h/2), (size_t)(w/2), _srcCbRB };
    vImage_Buffer tCbBuf = { _tmpCb, (size_t)(_winH/2), (size_t)(_winW/2), _tmpCbRB };
    vImageAffineWarpCG_Planar8(&sCbBuf, &tCbBuf, NULL, &_xfUV, 128,
                               kvImageBackgroundColorFill | kvImageHighQualityResampling);
    vImage_Buffer sCrBuf = { _srcCr, (size_t)(h/2), (size_t)(w/2), _srcCbRB };
    vImage_Buffer tCrBuf = { _tmpCr, (size_t)(_winH/2), (size_t)(_winW/2), _tmpCbRB };
    vImageAffineWarpCG_Planar8(&sCrBuf, &tCrBuf, NULL, &_xfUV, 128,
                               kvImageBackgroundColorFill | kvImageHighQualityResampling);

    // 4) 交织回放大窗 UV
    interleave_uv(_tmpCb, _tmpCbRB, _tmpCr, _tmpUV, (size_t)_winW, _winW/2, _winH/2);

    // 5) 贴放大窗到输出帧左下角
    for (int r = 0; r < _winH; r++)
        memcpy(dY + (size_t)(_winY+r)*dYRB + _winX, _tmpY + (size_t)r*_tmpYRB, (size_t)_winW);
    for (int r = 0; r < _winH/2; r++)
        memcpy(dUV + (size_t)(_winY/2+r)*dUVRB + _winX, _tmpUV + (size_t)r*_winW, (size_t)_winW);

    // 6) 时间条：从源帧紧贴字截取，放大 kTbScale，贴到放大窗底部居中
    if (_tbW > 0 && _tbH > 0 && _tbSX >= 0 && _tbSY >= 0 &&
        _tbSX + _tbSW <= w && _tbSY + _tbSH <= h) {
        vImage_Buffer tbSrcY = { sY + (size_t)_tbSY*sYRB + _tbSX, (size_t)_tbSH, (size_t)_tbSW, sYRB };
        vImage_Buffer tbDstY = { _tbY, (size_t)_tbH, (size_t)_tbW, _tbYRB };
        vImageScale_Planar8(&tbSrcY, &tbDstY, NULL, kvImageHighQualityResampling);

        int suX = _tbSX/2, suY = _tbSY/2, suW = _tbSW/2, suH = _tbSH/2;
        vImage_Buffer tbSrcCb = { _srcCb + (size_t)suY*_srcCbRB + suX, (size_t)suH, (size_t)suW, _srcCbRB };
        vImage_Buffer tbDstCb = { _tbCb, (size_t)(_tbH/2), (size_t)(_tbW/2), _tbCbRB };
        vImageScale_Planar8(&tbSrcCb, &tbDstCb, NULL, kvImageHighQualityResampling);
        vImage_Buffer tbSrcCr = { _srcCr + (size_t)suY*_srcCbRB + suX, (size_t)suH, (size_t)suW, _srcCbRB };
        vImage_Buffer tbDstCr = { _tbCr, (size_t)(_tbH/2), (size_t)(_tbW/2), _tbCbRB };
        vImageScale_Planar8(&tbSrcCr, &tbDstCr, NULL, kvImageHighQualityResampling);
        interleave_uv(_tbCb, _tbCbRB, _tbCr, _tbUV, (size_t)_tbW, _tbW/2, _tbH/2);

        int px = _winX + _tbDX, py = _winY + _tbDY;
        for (int r = 0; r < _tbH; r++)
            memcpy(dY + (size_t)(py+r)*dYRB + px, _tbY + (size_t)r*_tbYRB, (size_t)_tbW);
        for (int r = 0; r < _tbH/2; r++)
            memcpy(dUV + (size_t)(py/2+r)*dUVRB + px, _tbUV + (size_t)r*_tbW, (size_t)_tbW);
    }

    CVPixelBufferUnlockBaseAddress(src, 0);
    CVPixelBufferUnlockBaseAddress(dst, 0);
    return dst;
}

/// 2.0.9 双画面：输出独立 PiP 放大帧（按档固定分辨率，只含斜框转正放大 + 时间条，无全景）。
/// 源帧 UV 拆分与时间条源截取复用 composeFrame 的预计算，避免重复开销。
- (CVPixelBufferRef)composeZoomFrame:(CVPixelBufferRef)src {
    if (!src || !_prepared) return NULL;
    int w = (int)CVPixelBufferGetWidth(src), h = (int)CVPixelBufferGetHeight(src);
    if (w != _srcW || h != _srcH) [self prepareForWidth:w height:h];
    if (!_prepared) return NULL;

    NSDictionary *attrs = @{
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey:
            @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    };
    CVPixelBufferRef dst = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, _pipW, _pipH,
                            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            (__bridge CFDictionaryRef)attrs, &dst) != kCVReturnSuccess || !dst)
        return NULL;

    if (CVPixelBufferLockBaseAddress(src, 0) != kCVReturnSuccess ||
        CVPixelBufferLockBaseAddress(dst, 0) != kCVReturnSuccess) {
        CVPixelBufferRelease(dst); return NULL;
    }

    uint8_t *sY = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(src, 0);
    uint8_t *sUV = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(src, 1);
    uint8_t *dY = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, 0);
    uint8_t *dUV = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, 1);
    size_t sYRB = CVPixelBufferGetBytesPerRowOfPlane(src, 0);
    size_t sUVRB = CVPixelBufferGetBytesPerRowOfPlane(src, 1);
    size_t dYRB = CVPixelBufferGetBytesPerRowOfPlane(dst, 0);
    size_t dUVRB = CVPixelBufferGetBytesPerRowOfPlane(dst, 1);

    // 1) 拆源 UV -> Cb/Cr
    deinterleave_uv(sUV, sUVRB, _srcCb, _srcCbRB, _srcCr, w/2, h/2);

    // 2) 斜框转正放大（三平面 warp，目标=整个放大帧）
    vImage_Buffer sYBuf = { sY, (size_t)h, (size_t)w, sYRB };
    vImage_Buffer tYBuf = { _pipY, (size_t)_pipH, (size_t)_pipW, _pipYRB };
    vImageAffineWarpCG_Planar8(&sYBuf, &tYBuf, NULL, &_pipXfY, 16,
                               kvImageBackgroundColorFill | kvImageHighQualityResampling);
    vImage_Buffer sCbBuf = { _srcCb, (size_t)(h/2), (size_t)(w/2), _srcCbRB };
    vImage_Buffer tCbBuf = { _pipCb, (size_t)(_pipH/2), (size_t)(_pipW/2), _pipCbRB };
    vImageAffineWarpCG_Planar8(&sCbBuf, &tCbBuf, NULL, &_pipXfUV, 128,
                               kvImageBackgroundColorFill | kvImageHighQualityResampling);
    vImage_Buffer sCrBuf = { _srcCr, (size_t)(h/2), (size_t)(w/2), _srcCbRB };
    vImage_Buffer tCrBuf = { _pipCr, (size_t)(_pipH/2), (size_t)(_pipW/2), _pipCbRB };
    vImageAffineWarpCG_Planar8(&sCrBuf, &tCrBuf, NULL, &_pipXfUV, 128,
                               kvImageBackgroundColorFill | kvImageHighQualityResampling);

    // 3) 交织回放大帧 UV
    interleave_uv(_pipCb, _pipCbRB, _pipCr, _pipUV, (size_t)_pipW, _pipW/2, _pipH/2);

    // 4) 放大帧拷贝（无全景，从 0,0 铺满）
    for (int r = 0; r < _pipH; r++)
        memcpy(dY + (size_t)r*dYRB, _pipY + (size_t)r*_pipYRB, (size_t)_pipW);
    for (int r = 0; r < _pipH/2; r++)
        memcpy(dUV + (size_t)r*dUVRB, _pipUV + (size_t)r*_pipW, (size_t)_pipW);

    // 5) 时间条：源 OSD 等比放大到放大帧占比，贴底部居中
    if (_pipTbW > 0 && _pipTbH > 0 && _tbSX >= 0 && _tbSY >= 0 &&
        _tbSX + _tbSW <= w && _tbSY + _tbSH <= h) {
        vImage_Buffer tbSrcY = { sY + (size_t)_tbSY*sYRB + _tbSX, (size_t)_tbSH, (size_t)_tbSW, sYRB };
        vImage_Buffer tbDstY = { _pipTbY, (size_t)_pipTbH, (size_t)_pipTbW, _pipTbYRB };
        vImageScale_Planar8(&tbSrcY, &tbDstY, NULL, kvImageHighQualityResampling);

        int suX = _tbSX/2, suY = _tbSY/2, suW = _tbSW/2, suH = _tbSH/2;
        vImage_Buffer tbSrcCb = { _srcCb + (size_t)suY*_srcCbRB + suX, (size_t)suH, (size_t)suW, _srcCbRB };
        vImage_Buffer tbDstCb = { _pipTbCb, (size_t)(_pipTbH/2), (size_t)(_pipTbW/2), _pipTbCbRB };
        vImageScale_Planar8(&tbSrcCb, &tbDstCb, NULL, kvImageHighQualityResampling);
        vImage_Buffer tbSrcCr = { _srcCr + (size_t)suY*_srcCbRB + suX, (size_t)suH, (size_t)suW, _srcCbRB };
        vImage_Buffer tbDstCr = { _pipTbCr, (size_t)(_pipTbH/2), (size_t)(_pipTbW/2), _pipTbCbRB };
        vImageScale_Planar8(&tbSrcCr, &tbDstCr, NULL, kvImageHighQualityResampling);
        interleave_uv(_pipTbCb, _pipTbCbRB, _pipTbCr, _pipTbUV, (size_t)_pipTbW, _pipTbW/2, _pipTbH/2);

        int px = _pipTbDX, py = _pipTbDY;
        for (int r = 0; r < _pipTbH; r++)
            memcpy(dY + (size_t)(py+r)*dYRB + px, _pipTbY + (size_t)r*_pipTbYRB, (size_t)_pipTbW);
        for (int r = 0; r < _pipTbH/2; r++)
            memcpy(dUV + (size_t)(py/2+r)*dUVRB + px, _pipTbUV + (size_t)r*_pipTbW, (size_t)_pipTbW);
    }

    CVPixelBufferUnlockBaseAddress(src, 0);
    CVPixelBufferUnlockBaseAddress(dst, 0);
    return dst;
}

@end
